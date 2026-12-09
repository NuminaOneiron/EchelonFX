# EchelonFX Effect Catalog

A complete reference to every EchelonFX effect, its implementation selector, and every user-facing setting group. The suite is **22 effects**: one shared foundation (the Framework) plus 21 user-facing effects across five folders (Cinematic, Color, Detail, Lighting, Reconstruction).

**How the suite is organized.** The `EchelonFX_Framework` effect is the root: it owns the global defaults for every shared contract — Quality, Blending, Film Grain, Depth Buffer, Motion Vectors, Chromatic Aberration, Debanding & Dithering, and Debug — and publishes them once per frame into a shared control texture. Every other effect carries its own **primary group** (its dedicated artistic controls and its implementation selector) followed by a **shared tail** of those same contract groups, each gated by an `Override…` toggle. When the toggle is off, the effect inherits the Framework global; when on, it uses its own values. Each Override toggle carries the `ui_category_toggle = 1` annotation: on ReShade 6.0+ the overlay collapses the toggle's whole group while it is off (only the toggle stays visible) and expands the member set the moment it is enabled, so the UI mirrors the inherited-state semantics; on older versions the annotation is ignored and groups render expanded as before. Every group that is NOT an Override toggle additionally carries the `ui_category_closed = 1` annotation on its first uniform: the ReShade variable editor honors it by rendering the group's expander node collapsed by default (the annotation suppresses the `ImGuiTreeNodeFlags_DefaultOpen` flag; the manual expand/collapse choice persists in the overlay's UI state, so the user is never locked out — older ReShade versions ignore the annotation and render expanded as before). Effects that cannot meaningfully use a contract omit its group entirely (for example, VolumetricFog and VolumetricDust have no Motion Vectors group — they are motion consumers, not providers (the fog's World Space positioning and the dust's World Space anchoring sample the framework's published motion vectors through the centralized EFX_Spatial_ contract while the group itself stays a Framework-only provider concern); ColorTone and HDR carry no Chromatic Aberration group because they are global color transforms).

The setting lists below use this shape for every uniform:

- **`uniform_name`** *(type)* — **UI Label**: concise description of what it controls.

Implementation selectors are listed as numbered entries matching their `ui_items` order, each with a one-line description sourced from the file header.

---

## EchelonFX_Framework

*Structural foundation of the EchelonFX group — hosts every shared/global system and publishes them, once per frame, into the shared 12×1 control texture.*

**Implementation selector** — `EFX_Motion_Implementation` — *Implementation*:
0. Same-Pixel Validation — zero-search correspondence check of the same pixel against the previous frame; confidence from color agreement, modulated by local stability span. Cheapest; no search.
1. Nine-Point Local Match — bounded small-window block matching (center + 4 axial + 4 diagonal) with optional half-texel subpixel refinement; the generalization of the default Temporal Stabilization estimator.
2. Coarse-to-Fine Pyramid — two-level multiscale search (1/16 seed grid, 1/4 refinement) for large displacements at bounded cost.
3. Quantized Quarter-Res — reduced-resolution (1/4) estimation with flow snapped to a 2-px lattice; the deliberate low-cost / stepped-precision point of the family, with candidate-margin ambiguity rejection.

All four publish the identical versioned vector/confidence/validity contract; they differ only in estimation quality and cost.

### Quality
- **`EFX_Framework_Quality`** *(int/combo)* — **Quality**: Global quality level applied by every effect whose own quality selector is set to `Global`. Items: Performance / Balanced / Quality / Ultra.

### Blending
- **`EFX_Framework_Blend`** *(int/combo)* — **Blend Mode**: Global composite method for every effect that hasn't enabled its own Override. Normal keeps regional composition; Add–Hard Mix cover classic + Photoshop + W3C modes.
- **`EFX_Framework_Opacity`** *(float/slider)* — **Opacity**: Global final mix between the game image and each effect's result (applies unless the effect overrides). Range 0–1.

### Film Grain

- **`EFX_Framework_GrainEnable`** *(bool)* — **Enable Film Grain**: Master switch of the shared film-grain system. When enabled, the selected grain implementation is synthesized and applied globally across the entire screen by the framework's own full-screen grain pass — the last pass of this technique, so the motion estimator and its frame history stay grain-free while every downstream effect consumes the grainy frame. An Implementation of None and a Film Grain Amount of 0 each bypass before any noise evaluation (bit-identical at zero cost). When disabled, no global grain is applied and only effects with their own Override Film Grain toggle enabled contribute grain inside their affected regions.
- **`EFX_Framework_GrainImplementation`** *(int/combo)* — **Implementation**: Grain synthesis method of the shared film-grain system; every implementation consumes the same six shared controls below. Items: None / Emulsion (the suite's pinned core: a temporally stable bilinear value-noise cell field) / Digital Sensor (Box-Muller gaussian sensor noise inside a quasi-HDR round trip) / Energy Conservative (gamma-shaped zero-mean white noise) / Rotated Perlin (three independently rotated 3D Perlin fields with a slow continuous drift — the family's only temporal signature) / Gaussian Multiplicative (multiplicative gaussian gain around 1.0) / Density Perlin (z-layered Perlin with density shaping and the highlight negative-noise trick) / Quantized Halide (stochastic quantization grain) / Simplex Gradient (simplex gradient noise through the per-channel anti-clip guard).
- **`EFX_Framework_GrainAmount`** *(float/slider)* — **Film Grain Amount**: Strength of the synthesized grain, normalized across all implementations (0 bypasses before any hash evaluation — bit-identical at zero cost). Range 0–1.
- **`EFX_Framework_GrainSize`** *(float/slider)* — **Film Grain Size**: Grain cell size in pixels; small values give fine-grained emulsions, large values the coarse grain of high-ISO film stocks. Range 0.25–4.
- **`EFX_Framework_GrainAnchor`** *(float/slider)* — **Grain Anchor**: The luminance the grain response is centered on (grain strongest here, the film's exposure middle-gray anchor); shared by every implementation. Range 0–1, default 0.18.
- **`EFX_Framework_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: How far below the anchor the grain response fades out (the clear negative's shadow floor); 0 keeps full grain to pure black. Range 0–1.
- **`EFX_Framework_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: How far above the anchor the grain response fades out (the dye-density-compressed highlight floor); 0 keeps full grain through pure white. Range 0–1.
- **`EFX_Framework_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: Mix between fully-correlated monochrome grain (0, classic silver-halide structure) and independent per-channel dye-layer grain (1, color-film structure). Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_Framework_DepthDetection`** *(bool)* — **Depth Buffer Presence Detection**: Auto-identifies usable depth through the degenerate-content variation scan (which subsumes the legacy bufready_depth availability signal — ReShade 5.0+ silently dropped that source string, so the scan is authoritative on every version); while off/unavailable all depth-dependent features deactivate then auto-reactivate. The baseline below remains independently configurable.
- **`EFX_Framework_DepthBaseline`** *(float/slider)* — **Depth Buffer Baseline**: Global floor on the near boundary of every depth range so depth effects don't hit game UI; 0 (default) keeps whole-depth behavior; 80 makes Full Screen [0.80, 1]. Range 0–100 percent.
- **`EFX_Framework_DepthLayer`** *(int/combo)* — **Depth Range**: Global depth range preset. Items: Full Screen / Foreground / Midground / Background / Midground + Background / Custom Range.
- **`EFX_Framework_DepthNear`** *(float/slider)* — **Near Depth Layer**: Global near culling point for Custom Range (0 = near plane); ignored by other presets. Range 0–1.
- **`EFX_Framework_DepthFar`** *(float/slider)* — **Far Depth Layer**: Global far culling point for Custom Range (1 = far plane/sky); ignored by other presets. Range 0–1.
- **`EFX_Framework_DepthCull`** *(float/slider)* — **Culling Softness**: Global width of smooth transition at both culling points; 0 = hard step. Range 0–0.25.

### Motion Vectors
- **`EFX_Motion_Implementation`** *(int/combo)* — **Implementation**: Active motion-vector estimation algorithm of the shared provider (see the implementation list above).
- **`EFX_Motion_Quality`** *(int/combo)* — **Quality**: Estimation quality tier of the shared provider. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_Motion_Enable`** *(bool)* — **Enable Motion Vectors**: Master switch of the shared provider, disabled by default; off publishes explicit invalid state (validity 0) every frame, never leaving stale vectors.
- **`EFX_Motion_SearchRadius`** *(float/slider)* — **Motion Search Radius (Pixels)**: Max per-stage candidate offset (full-res px) for search-based impls; Same-Pixel no-op, Pyramid keeps neutral fallback. Range 1–16.
- **`EFX_Motion_ConfidenceThreshold`** *(float/slider)* — **Confidence Threshold**: Min raw confidence for a vector to publish as valid; below → validity 0 (untrusted), never masquerading as valid zero. Range 0–1.
- **`EFX_Motion_Subpixel`** *(bool)* — **Subpixel Refinement**: Lets search-based impls refine below one pixel (half-texel at Quality, quarter-texel at Ultra); neutral for Same-Pixel and Quantized Quarter-Res.
- **`EFX_Motion_AdaptiveSearch`** *(bool)* — **Adaptive Search**: Permits search-based impls to stop early once a near-exact match is found, never exceeding the tier budget.
- **`EFX_Motion_DepthAssist`** *(bool)* — **Depth-Assisted Validation**: Folds linearized depth into the match cost (full-res impls only) to suppress matches across depth discontinuities; degrades to color-only without usable depth.
- **`EFX_Motion_AmbiguityReject`** *(float/slider)* — **Ambiguity Rejection**: Rejects matches whose best-vs-runner-up cost margin falls below this fraction (publishes untrusted); 0 disables. Range 0–1.
- **`EFX_Motion_MaxDisplacement`** *(float/slider)* — **Maximum Accepted Displacement (Pixels)**: Largest current-to-previous displacement published as valid (full-res px); matches beyond are clamped out of validity. Range 1–256.
- **`EFX_Motion_InvalidMode`** *(int/combo)* — **Invalid-Vector Handling**: What RG channels carry for an INVALID publication. Items: Erase (zero vectors) / Preserve raw estimate.

### Chromatic Aberration
- **`EFX_Framework_CA`** *(int/combo)* — **Chromatic Aberration**: Global lens-fringe style for every CA-capable effect that hasn't overridden. Items: None / RGB Shift / Radial Zoom / Spectral Dispersion / Spectral Fringe / Lens Profile.
- **`EFX_Framework_CAStrength`** *(float/slider)* — **CA Strength**: Global displacement magnitude of the selected CA style; 0 disables fringing. Range 0–1.
- **`EFX_Framework_CASpread`** *(float/slider)* — **CA Spread**: Global spatial spread of the fringe; scales the radial displacement of every CA mode. Range 0–2, 1.0 neutral. (The former `EFX_Framework_CALensRed` / `EFX_Framework_CALensBlue` / `EFX_Framework_CALensPower` lens-shape sliders were retired: the Lens Profile shape is a fixed physical constant with red/blue amplitudes at 1.0.)

### Debanding & Dithering
- **`EFX_Framework_DebandMode`** *(int/combo)* — **Debanding System**: Global debanding applied to every effect's composite output (haasn-style, no temporal randomness). Items: Off / Standard / Advanced.
- **`EFX_Framework_DebandStrength`** *(float/slider)* — **Debanding Strength**: How far accepted neighborhood evidence may pull a pixel toward the local average; 0 untouched, 1 full weighted average. Range 0–1.
- **`EFX_Framework_DebandThreshold`** *(float/slider)* — **Banding Detection Threshold**: Sensitivity in LSB units of resolved output bit depth; samples within this distance count as banding evidence. Range 0–4.
- **`EFX_Framework_DebandSampling`** *(int/combo)* — **Sampling Quality**: Global debanding neighborhood footprint/behavior. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_Framework_DitherMode`** *(int/combo)* — **Dithering System**: Global dither after debanding, before the quantizing write. Items: Off / Ordered (8×8 Bayer) / Blue Noise (shared high-pass-ranked tile).
- **`EFX_Framework_DitherStrength`** *(float/slider)* — **Dithering Strength**: Global amplitude of the dither signal; 1.0 = classic full-scale (±0.5 LSB); 0 disables. Range 0–1.
- **`EFX_Framework_OutputBitDepth`** *(int/combo)* — **Output Bit Depth**: Output precision the dither amplitude and banding threshold compute against. Items: Auto / 6-bit / 8-bit / 10-bit / 16-bit.

### Debug
- **`EFX_Framework_DebugSplit`** *(int/combo)* — **Split Screen Side**: Which half of the shared Split Screen A/B diagnostic shows the processed output (framework-only). Items: Right / Left.
- **`EFX_Framework_Debug`** *(int/combo)* — **Debug View**: Global diagnostic view applied to every effect; Normal hands control to each effect's own Debug group. Items: Normal / Split Screen A/B / Raw Effect / Absolute Difference / Signed Contribution / Depth Buffer.

**Screenshot guard (shared debug contract).** While ReShade captures a screenshot, the framework publishes 1.0 into control texel 9.w (`EFX_Framework_ScreenshotActive`, the `screenshot` special uniform) and the shared debug compositor collapses every diagnostic view (2 and above) to the processed frame for that capture — a screenshot can never accidentally record a diagnostic view left selected. Normal (0) and Split Screen A/B (1) are unaffected (a deliberately framed A/B comparison screenshot stays valid); with the framework disabled, or on ReShade versions where the `screenshot` source is unknown, the guard is inert.

---

## EchelonFX_SpatialAA

*EchelonFX single-pass spatial edge anti-aliasing; no temporal history or motion vectors required.*

**Implementation selector** — `EFX_AA_Implementation` — *Implementation*:
0. Luma Edge AA — luma-range edge detection + weighted spatial averaging.
1. Color Edge AA — per-channel color-range edge detection (catches chromatic edges luma misses).
2. Soft Spatial AA — softer weighted averaging including the center pixel.
3. Directional 8-Tap Resolve — directional 8-neighbor resolve that averages ACROSS the dominant gradient (perpendicular to the detected edge, so the resolve actually changes the aliased signal).
4. SMAA-Style Edge Detect — single-pass SMAA 1x lineage: 1st-order luma cross (N/S/E/W), a dominant gradient direction verdict (horizontal vs vertical), 2nd-order taps along the perpendicular axis for U/L/Z pattern discrimination, and a subpixel offset blend that respects edge contrast.

### Spatial Anti-Aliasing
- **`EFX_AA_Implementation`** *(int/combo)* — **Implementation**: Edge detector and resolve selector (see above).
- **`EFX_AA_Quality`** *(int/combo)* — **Quality**: Performance dampens the edge mix; the Directional 8-Tap Resolve additionally uses only its four axial samples at Performance and adds four diagonal samples with stronger mixing at Balanced and above (the other implementations resolve identically from Balanced upward). The SMAA-Style Edge Detect implementation widens its 2nd-order neighbor search: Performance uses the 1st-order cross only, Balanced adds 2nd-order taps on the dominant axis (U-pattern detection), Quality adds the two counter-axis 2nd-order taps (L/Z-pattern discrimination), Ultra additionally rounds the pattern edges with a 4-tap diagonal gather. Global follows the framework. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_AA_Threshold`** *(float/slider)* — **Edge Threshold**: Neighborhood luma (or per-channel) range above which pixels count as edges; lower values smooth more pixels. Range 0.005–0.25, step 0.005.
- **`EFX_AA_Strength`** *(float/slider)* — **Strength**: Maximum blend toward the neighborhood average on detected edges, before quality and edge gating. Range 0–1, step 0.05.
- **`EFX_AA_EdgeResponseFloor`** *(float/slider)* — **Edge Response Floor**: The normalized edge-response dead zone — detected edges at or below this floor receive no anti-aliasing regardless of Strength, ramping to full strength at edge 1.0; the second, normalized knee on top of the Threshold. Lower responds to fainter edges, higher demands a stronger edge before smoothing engages. Range 0–0.5, step 0.01, default 0.35 (the former fixed constant, re-exposed); 0 responds to every detected edge. The depth-aware suppression's fetch gate keys on the same floor.
- **`EFX_AA_SubpixelMix`** *(float/slider)* — **Subpixel Accuracy**: SMAA-Style Edge Detect only: how strongly the detected subpixel edge position offsets the blend — 0 disables subpixel refinement (pattern-only resolve, classic spatial-AA behavior), 1 is the full SMAA-style subpixel offset; other implementations are unaffected. Range 0–1, step 0.05.
- **`EFX_AA_DepthAware`** *(bool)* — **Depth-Aware Edge Gating**: When valid depth is available, suppress edge detection across depth discontinuities so foreground silhouettes do not smear into the background; disable for UI / overlay-only frames where depth is unavailable or unrepresentative. On by default.

### Debanding & Dithering
- **`EFX_AA_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses this effect's own D&D values instead of framework globals; off by default.
- **`EFX_AA_DebandMode`** *(int/combo)* — **Debanding System**: Per-effect counterpart of the framework debanding selector. Items: Off / Standard / Advanced.
- **`EFX_AA_DebandStrength`** *(float/slider)* — **Debanding Strength**: Per-effect debanding intensity; how far accepted evidence may pull output toward local average. Range 0–1.
- **`EFX_AA_DebandThreshold`** *(float/slider)* — **Banding Detection Threshold**: Per-effect sensitivity in LSB units of resolved output bit depth. Range 0–4.
- **`EFX_AA_DebandSampling`** *(int/combo)* — **Sampling Quality**: Per-effect debanding neighborhood footprint. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_AA_DitherMode`** *(int/combo)* — **Dithering System**: Per-effect dither after debanding. Items: Off / Ordered / Blue Noise.
- **`EFX_AA_DitherStrength`** *(float/slider)* — **Dithering Strength**: Per-effect dither amplitude; 1.0 = full-scale (±0.5 LSB). Range 0–1.
- **`EFX_AA_OutputBitDepth`** *(int/combo)* — **Output Bit Depth**: Per-effect output precision for dither/threshold scaling. Items: Auto / 6-bit / 8-bit / 10-bit / 16-bit.

### Debug
- **`EFX_AA_Debug`** *(int/combo)* — **Debug View**: Diagnostic views; 0–5 shared contract, 6 edge mask, 7–9 shared D&D diagnostics. Items: Normal / Split Screen A/B / Raw Effect / Absolute Difference / Signed Contribution / Depth Buffer / Edge Mask / Banding Detection / Debanding Contribution / Dithering Signal.

---

## EchelonFX_AtrousDenoiser

*EchelonFX multi-pass à-trous-inspired denoiser — three edge-aware 3×3 iterations at dilation 1/2/4 (compact post-process filter, not SVGF). Three-pass structure (Step 1 → Step 2 → composite) running through two pooled ceil-half RGBA16F scratch buffers; the filter quality resolves through the shared framework Global mechanism.*

**Implementation selector** — `EFX_ATR_Implementation` — *Implementation*:
0. Standard 1/2/4 — three iterations at dilation steps 1, 2, 4.
1. Conservative 0.75/1.5/3 — three iterations at tighter dilation steps 0.75, 1.5, 3.
2. Wide 2/4/8 — three iterations at wider dilation steps 2, 4, 8.

### Multi-Pass Atrous
- **`EFX_ATR_Implementation`** *(int/combo)* — **Implementation**: Dilation schedule selector (see above).
- **`EFX_ATR_Quality`** *(int/combo)* — **Quality**: Per-pass kernel support and blend strength: Performance and Balanced run the exact order-2 B-spline 3x3 kernel (8 taps, center 4/16) at a 0.75/0.85 blend scale, Quality the order-4 B-spline 5x5 (24 taps, center 36/256) at 0.92, and Ultra the order-6 B-spline 7x7 (48 taps, center 400/4096) at 1.0 - each tier one exact separable kernel, so the wider tiers suppress lower-frequency noise. The dilation schedule itself comes from Implementation. Global follows the framework. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_ATR_UseDepth`** *(bool)* — **Enable Depth-Aware Weighting** (renamed from the earlier "Enable Depth Edge Protection" to resolve the near-identical label collision with its own slider and to match the Spatial Denoiser's naming): When valid depth is available, reduce filtering across depth discontinuities through the plain depth-difference stop. On by default; independent of Normal-Aware Weighting, which keys on depth availability alone (the former form silently required both toggles).
- **`EFX_ATR_Strength`** *(float/slider)* — **Strength**: Blend toward the filtered result in each pass, scaled by the Quality multiplier. Range 0–1, step 0.05.
- **`EFX_ATR_ColorSigma`** *(float/slider)* — **Color Edge Protection**: Higher values reject color-dissimilar neighbors more strongly. Range 1–64, step 1.
- **`EFX_ATR_DepthSigma`** *(float/slider)* — **Depth Edge Protection**: Higher values reject depth-dissimilar neighbors more strongly. Range 1–128, step 1.
- **`EFX_ATR_NormalAware`** *(bool)* — **Enable Normal-Aware Weighting**: When valid depth is available, compute the center surface normal from the depth gradient and apply the SVGF-style plane-bilateral edge-stop — neighbors whose depth disagrees with the center's tilt are rejected more strongly than the pure depth-difference weight alone, preserving silhouettes and sharp geometry edges better across the wavelet iterations. Adds four extra depth fetches per pass (the axial depth cross for the center normal); disable for UI / overlay-only frames. Off by default.
- **`EFX_ATR_NormalSigma`** *(float/slider)* — **Normal Edge Protection**: Higher values reject normal-dissimilar neighbors more strongly (the plane-bilateral edge-stop); active only while Enable Normal-Aware Weighting is on. Range 0–32, step 0.5.
- **`EFX_ATR_VarianceGuided`** *(bool)* — **Enable Variance-Guided Filtering**: Each wavelet iteration computes the local luma variance from its 3×3 neighborhood and modulates the per-pass blend strength — smooth regions (low variance) receive up to 15% stronger smoothing, edges (high variance) up to 30% weaker smoothing to preserve detail (the SVGF variance-guided filtering approach, applied per-pass with zero extra texture fetches). Off by default.
- **`EFX_ATR_MomentClamp`** *(float/slider)* — **Moment Output Clamp**: Tier 2 anti-overshoot guard on the composite output (the shared `EFX_NeighborhoodMoments` core of EchelonFX_Common.fxh): the final filtered result is clamped into the source's own 3×3 neighborhood box (the shared moments' per-channel extremes, widened by the dial-scaled 25%-per-unit pad), so a wide-dilation wavelet iteration can no longer ring or overshoot past the signal the neighborhood actually carries. 0 (the default) keeps the default output bit-identical; the clamp is skipped entirely at Strength 0 (the documented neutral fold). Range 0–1, step 0.05.

### Debanding & Dithering
- **`EFX_ATR_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses this effect's own D&D values instead of framework globals; off by default.
- **`EFX_ATR_DebandMode`** *(int/combo)* — **Debanding System**: Per-effect counterpart. Items: Off / Standard / Advanced.
- **`EFX_ATR_DebandStrength`** *(float/slider)* — **Debanding Strength**: Per-effect debanding intensity. Range 0–1.
- **`EFX_ATR_DebandThreshold`** *(float/slider)* — **Banding Detection Threshold**: Per-effect sensitivity in LSB units. Range 0–4.
- **`EFX_ATR_DebandSampling`** *(int/combo)* — **Sampling Quality**: Per-effect debanding neighborhood footprint. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_ATR_DitherMode`** *(int/combo)* — **Dithering System**: Per-effect dither after debanding. Items: Off / Ordered / Blue Noise.
- **`EFX_ATR_DitherStrength`** *(float/slider)* — **Dithering Strength**: Per-effect dither amplitude; 1.0 = full-scale. Range 0–1.
- **`EFX_ATR_OutputBitDepth`** *(int/combo)* — **Output Bit Depth**: Per-effect output precision. Items: Auto / 6-bit / 8-bit / 10-bit / 16-bit.

### Debug
- **`EFX_ATR_Debug`** *(int/combo)* — **Debug View**: Diagnostic views; 0–5 shared contract, 6 final weight/edge response, 7–8 step-1/step-2 buffers, 9–11 shared D&D diagnostics.

---

## EchelonFX_SpatialDenoiser

*EchelonFX Spatial Denoiser — spatial edge-aware filters for final color and post-process noise (not a signal-aware RT denoiser like NRD).*

**Implementation selector** — `EFX_DN_Implementation` — *Implementation*:
0. Cross-Bilateral 5-Tap — center + 4 axial rational bilateral weights.
1. Atrous-Inspired 9-Tap — single sparse 3×3 wavelet-style pass (not full iterative SVGF).
2. Impulse / Firefly Clamp — outlier clamp using the 4 axial neighbors as a robust local estimate; suppresses isolated high-frequency impulses while preserving depth edges.
3. Variance-Guided Adaptive Filter — local first/second-moment variance proxy; flat regions get stronger suppression, high-contrast edges retain more center signal.

### Spatial Denoising
- **`EFX_DN_Implementation`** *(int/combo)* — **Implementation**: Spatial denoising method selector (see above).
- **`EFX_DN_Quality`** *(int/combo)* — **Quality**: Widens the filter footprint (tap dilation 1.0/1.25/2.0/3.0 pixels at Performance through Ultra) and adds 2nd-order axial taps at Quality, 2nd-order diagonal taps at Ultra for the SVGF Wavelet implementation; the Variance-Guided implementation widens its neighborhood to 5/5/9/13 samples. The Implementation selector sets the kernel. Global follows the framework. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_DN_UseDepth`** *(bool)* — **Enable Depth-Aware Weighting**: When valid depth is available, reduce filtering across depth discontinuities; disable for UI-only/noisy overlays. On by default.
- **`EFX_DN_Strength`** *(float/slider)* — **Strength**: Blend toward the filtered result; the variance-guided implementation also modulates this by variance and edge confidence. Range 0–1, step 0.05.
- **`EFX_DN_ColorSigma`** *(float/slider)* — **Color Edge Protection**: Higher values reject color-dissimilar neighbors more strongly. The Impulse / Firefly Clamp implementation inverts the gain — higher values detect and clamp impulses more aggressively (its protection is the built-in neighborhood clamp, and the slider drives that implementation's detection sensitivity) — and the Variance-Guided implementation additionally reuses the slider as its edge-magnitude scaler: higher values shorten the edge-confidence falloff, so more of the neighborhood passes the adaptive gate. Range 1–64, step 1.
- **`EFX_DN_DepthSigma`** *(float/slider)* — **Depth Edge Protection**: Higher values reject depth-dissimilar neighbors more strongly. Range 1–128, step 1.
- **`EFX_DN_SpatialSigma`** *(float/slider)* — **Spatial Sigma**: Gaussian spatial falloff sigma (in texels) for the bilateral kernel — 0 (the default) keeps the legacy rational spatial weights (1.0 axial, 0.5 diagonal, bit-identical to the default behavior); nonzero values switch to a Gaussian falloff exp2(−(dx²+dy²)/(2·sigma²)), a smoother kernel at the cost of an exp2 per tap. Range 0–8, step 0.25.
- **`EFX_DN_MomentClamp`** *(float/slider)* — **Moment Output Clamp**: Tier 2 anti-overshoot guard on the denoiser's output (the shared `EFX_NeighborhoodMoments` core of EchelonFX_Common.fxh): the response is clamped into the source's own 3×3 neighborhood box (the shared moments' per-channel extremes, widened by the dial-scaled 25%-per-unit pad), so no implementation can push a pixel past the signal its neighborhood actually carries. 0 (the default) keeps the default output bit-identical; the clamp is skipped entirely at Strength 0 (the documented neutral fold). Range 0–1, step 0.05.

### Debanding & Dithering
- **`EFX_DN_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses this effect's own D&D values instead of framework globals; off by default.
- **`EFX_DN_DebandMode`** *(int/combo)* — **Debanding System**: Per-effect counterpart. Items: Off / Standard / Advanced.
- **`EFX_DN_DebandStrength`** *(float/slider)* — **Debanding Strength**: Per-effect debanding intensity. Range 0–1.
- **`EFX_DN_DebandThreshold`** *(float/slider)* — **Banding Detection Threshold**: Per-effect sensitivity in LSB units. Range 0–4.
- **`EFX_DN_DebandSampling`** *(int/combo)* — **Sampling Quality**: Per-effect debanding neighborhood footprint. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_DN_DitherMode`** *(int/combo)* — **Dithering System**: Per-effect dither after debanding. Items: Off / Ordered / Blue Noise.
- **`EFX_DN_DitherStrength`** *(float/slider)* — **Dithering Strength**: Per-effect dither amplitude; 1.0 = full-scale. Range 0–1.
- **`EFX_DN_OutputBitDepth`** *(int/combo)* — **Output Bit Depth**: Per-effect output precision. Items: Auto / 6-bit / 8-bit / 10-bit / 16-bit.

### Debug
- **`EFX_DN_Debug`** *(int/combo)* — **Debug View**: Diagnostic views; 0–5 shared contract, 6 edge/residual mask, 7–9 shared D&D diagnostics.

---

## EchelonFX_TemporalStabilization

*EchelonFX Temporal Stabilization — opt-in temporal accumulation, consuming the shared Framework motion-vector provider (no longer estimates motion itself). Three full-resolution persistent textures — history color RGBA16F, history depth RG16F (linear depth + integer frame-epoch tag) and the resolved output RGBA16F, none pooled since their contents deliberately persist across frames — make this a memory-heavy optional effect; F9 (press) reseeds the history after enabling or on scene cuts.*

**Implementation selector** — `EFX_TAA_OutputMode` — *Output Mode*:
0. Temporal Stabilization — temporal accumulation/history validation mode (the history-tuning settings below apply).
1. Motion Blur (Estimated Flow) — motion-blur mode using the Framework's published current-to-previous motion vectors; not suitable for guaranteed object velocity (requires the shared provider enabled).
2. Filtered Motion Blur — shutter-angle filtered gather with velocity clipping, depth rejection, R2 jitter and asymmetric shutter weighting.

There is no separate `Implementation`-labeled uniform; Output Mode is the only multi-mode selector. Motion vectors come exclusively from the Framework provider.

### Temporal Stabilization
- **`EFX_TAA_OutputMode`** *(int/combo)* — **Output Mode**: Output mode selector (see above). Items: Temporal Stabilization / Motion Blur (Estimated Flow) / Filtered Motion Blur.
- **`EFX_TAA_Quality`** *(int/combo)* — **Quality**: History-validation neighborhood widens independently; Estimated-flow Motion Blur uses 2/3/4/6 taps per side, while Filtered Motion Blur uses 8/16/24/32 R2-jittered samples. (5/9/13/17 samples — each tier adds one tap ring: diagonals, wider axial, then wider diagonals); the depth agreement check runs at every tier when Enable Depth Rejection is on (quality-independent, gated only by the toggle and depth-buffer usability); controls this effect's temporal validation only (motion-est quality is the Framework's). Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_TAA_MotionBlurStrength`** *(float/slider)* — **Motion Blur Strength**: Smear length for both Motion Blur output modes, scaled by published motion vectors; ignored in stabilization mode. Range 0–2.
- **`EFX_TAA_FilteredShutterAngle`** *(float/slider)* — **Filtered Shutter Angle**: Exposure interval used only by Filtered Motion Blur, from 0–360 degrees; 180 is a half-frame shutter. Ignored by the other output modes.
- **`EFX_TAA_FilteredShutterAsymmetry`** *(float/slider)* — **Shutter Opening Bias**: Biases Filtered Motion Blur weighting toward the shutter-open or shutter-close side. 0.5 is symmetric. Ignored by the other output modes.
- **`EFX_TAA_FilteredJitter`** *(float/slider)* — **Filtered Sample Jitter**: R2 low-discrepancy sample placement; 0 is evenly spaced and 1 uses the strongest bounded offset. Ignored outside Filtered Motion Blur.
- **`EFX_TAA_FilteredVelocityClip`** *(float/slider)* — **Velocity Clip**: Blends the center vector toward the valid neighboring motion-vector component range to reduce edge and background smearing. Range 0–1.
- **`EFX_TAA_HistoryStabilizationHeader`** *(int/radio)* — *(inert section label "Temporal Stabilization: History Stabilization")*: the settings below tune the Temporal Stabilization mode's history validation and are ignored by Motion Blur mode.
- **`EFX_TAA_UseDepth`** *(bool)* — **Enable Depth Rejection**: Reduces history reuse across depth discontinuities when ReShade reports valid depth. On by default.
- **`EFX_TAA_HistoryBlend`** *(float/slider)* — **History Contribution**: Higher contribution stabilizes temporal noise but can leave trails; motion confidence and color/depth agreement modulate this. Range 0–0.95.
- **`EFX_TAA_ColorReject`** *(float/slider)* — **Color Change Rejection**: How strongly color change between frames reduces history reuse. Range 0.5–16.
- **`EFX_TAA_ShimmerReduction`** *(float/slider)* — **Temporal Shimmer Reduction**: Uses stable local neighborhoods to modestly increase clamped history reuse; high values may soften fine detail. Range 0–1.
- **`EFX_TAA_HistoryWeighting`** *(int/combo)* — **History Weighting**: Inverse-luminance (the temporal-supersampling lineage) scales final history by 1/(1+luma) so stale bright history can't keep a bright trail; Uniform keeps fixed blend. Items: Uniform / Inverse-Luminance.
- **`EFX_TAA_DepthReject`** *(float/slider)* — **Depth Change Rejection**: How strongly depth change reduces history reuse (requires valid game depth). Range 0–16, step 0.5.
- **`EFX_TAA_VarianceClamp`** *(float/slider)* — **Variance Clamp**: Tier 2 resolve-time variance clamp (the shared `EFX_NeighborhoodMoments` core): tightens the quality neighborhood box to the shared moments law (mean −/+ gamma·sigma + relax·|mean| per channel), so a one-tap firefly can no longer inflate the clamp by its full delta on the resolve side either; 0 (the default) keeps the default quality-ladder box bit-identical. Range 0–1, step 0.05.
- **`EFX_TAA_ClampPadding`** *(float/slider)* — **History Clamp Padding**: Resolve-time padding of the history clamp box — the 3x3 neighborhood min/max box widens by this amount per side before the history is clamped into it (the core ghost-versus-shimmer tradeoff of the resolve; previously the fixed 0.02 constant). 0 trusts the box exactly (fastest rejection, noisier boxes can shimmer); wider pads admit more history through partial-coverage frames (calmer image, slower ghost rejection). Range 0–0.1, step 0.005, default 0.02. Distinct from the store-time History Clamp mode's 25-percent-of-range pad.

### Motion Vectors
The consumer-side temporal refinement group (sits between the primary group and Debanding & Dithering); it inherits the framework's published validity and publish-side confidence gate by default.
- **`EFX_TAA_OverrideMotion`** *(bool)* — **Override Motion Vectors**: When enabled, this effect's own Confidence Threshold replaces the provider's publish-side confidence gate (the consumer applies its own acceptance policy to the raw published confidence); disabled by default — the effect inherits the provider's publish-side gate so the whole suite stays tuned from one control point.
- **`EFX_TAA_MotionConfidence`** *(float/slider)* — **Confidence Threshold**: Consumer-side confidence threshold: published vectors with confidence below this value are rejected (the resolve takes the documented current-frame fallback) — 0 accepts every vector the provider published, 1 requires near-exact matches; active only while Override Motion Vectors is enabled. Range 0–1, step 0.05.
- **`EFX_TAA_CatmullStrength`** *(float/slider)* — **Catmull-Rom History**: Catmull-Rom history resampling (the adaptive-thickness lineage): a Laplacian sharpen on the existing 4-tap bilinear history fetch, reducing the temporal blur cascade on high-feedback configurations; 0 (default) is bit-identical to bilinear resampling, nonzero values add the 4 corner fetches. Range 0–1, step 0.05.
- **`EFX_TAA_AdaptiveFeedback`** *(float/slider)* — **Adaptive Feedback**: Variance-aware feedback modulation (the variance-moments GI lineage): in high-variance regions (edges) the history weight drops toward 70% of the ceiling so a genuinely changing scene re-converges faster without giving up the noise resolution of static areas; 0 keeps the fixed round-2 EMA (bit-identical). Range 0–1, step 0.05.
- **`EFX_TAA_HistoryClamp`** *(int/combo)* — **History Clamp**: Store-time neighborhood clamp (the same-depth ghost cure, the standard TAA ghosting-prevention step, active only while temporal stabilization is on): Padded Range (the classic [min, max] box widened by 25% of the range per side — the validated baseline) / Variance Moments (mean ± gamma·sigma box, so a one-tap firefly can no longer inflate the clamp by its full delta) / YCoCg Variance (the chroma channels clamp tightly while the luma channel keeps its full statistical range, so colored ghost trails suppress harder). Items: Padded Range / Variance Moments / YCoCg Variance.
- **`EFX_TAA_AlignedClamp`** *(bool)* — **Motion-Aligned Clamp Box**: Tier 2 resolve-time refinement (the standard TAA ghosting cure): samples the resolve-time clamp neighborhood around the REPROJECTED history position instead of the current pixel, so a moving surface's clamp box tracks its own history; substantially reduces ghost trails on subpixel and moderate motion, zero extra fetch cost. Off by default.
- **`EFX_TAA_MotionDecay`** *(float/slider)* — **Motion Decay**: Tier 2 motion-distance decay (the shared temporal contract's law): fast apparent motion (pixels per frame) drops the history weight proportionally, so the accumulation cannot smear a fast pan into a trail while slow motion keeps the full ceiling; 0 keeps the fixed round-2 EMA (bit-identical). Range 0–1, step 0.05.
- **`EFX_TAA_DisocclusionRescue`** *(bool)* — **Disocclusion Rescue**: Tier 2 nearest-depth motion dilation (the shared `EFX_Motion_DilateNearest` rescue form): pixels whose published vector is invalid (newly revealed by an occluder leaving) inherit the valid vector of the nearest-depth neighbor in their 3×3 neighborhood, so disocclusion edges reproject the occluder's history; valid centers pass through at zero extra fetches. Off by default.

### Debanding & Dithering
- **`EFX_TAA_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses this effect's own D&D values instead of framework globals; off by default.
- **`EFX_TAA_DebandMode`** *(int/combo)* — **Debanding System**: Per-effect counterpart. Items: Off / Standard / Advanced.
- **`EFX_TAA_DebandStrength`** *(float/slider)* — **Debanding Strength**: Per-effect debanding intensity. Range 0–1.
- **`EFX_TAA_DebandThreshold`** *(float/slider)* — **Banding Detection Threshold**: Per-effect sensitivity in LSB units. Range 0–4.
- **`EFX_TAA_DebandSampling`** *(int/combo)* — **Sampling Quality**: Per-effect debanding neighborhood footprint. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_TAA_DitherMode`** *(int/combo)* — **Dithering System**: Per-effect dither after debanding. Items: Off / Ordered / Blue Noise.
- **`EFX_TAA_DitherStrength`** *(float/slider)* — **Dithering Strength**: Per-effect dither amplitude; 1.0 = full-scale. Range 0–1.
- **`EFX_TAA_OutputBitDepth`** *(int/combo)* — **Output Bit Depth**: Per-effect output precision. Items: Auto / 6-bit / 8-bit / 10-bit / 16-bit.

### Debug
- **`EFX_TAA_Debug`** *(int/combo)* — **Debug View**: Diagnostic views (15 entries); 0–5 shared contract, 6–8 inspect the shared provider's publication for this effect's input (6 Published Motion Vectors, 7 Motion Confidence, 8 Motion Validity / Publication — magenta flags no current-frame publication, check the Framework's Motion Vectors group), 9–11 this effect's temporal diagnostics (9 Reprojected History, 10 History Contribution, 11 History Rejection Reasons — color-coded per rejection reason; press F9 to reseed), 12–14 shared D&D diagnostics.

---

## EchelonFX_SkyAtmosphere

*Analytic sky gradient and sun disk with optional depth-keyed aerial perspective. The effect is texture-free and uses the shared depth, blend, grain, debanding/dithering and debug contracts.*

**Implementation selector** — `EFX_Sky_Implementation` — *Implementation*:
0. Analytic Sky — single-pass horizon/zenith gradient, turbidity haze and sun disk.
1. Aerial Perspective — blends scene pixels toward an atmospheric haze by normalized usable depth; when usable depth is absent, this implementation is an exact passthrough.

### Sky Atmosphere
- **`EFX_Sky_Implementation`** *(int/combo)* — **Implementation**: Analytic Sky or Aerial Perspective.
- **`EFX_Sky_Quality`** *(int/hidden compatibility key)* — Retained for existing presets but hidden: this analytic effect has no distinct quality-dependent algorithm or sampling workload.
- **`EFX_Sky_Strength`** *(float/slider)* — **Strength**: 0 is exact neutral; no sky computation runs at zero.
- **`EFX_Sky_HorizonHeight`** / **`EFX_Sky_HorizonSoftness`**: Sky horizon position and gradient softness.
- **`EFX_Sky_SunAzimuth`** / **`EFX_Sky_SunElevation`** / **`EFX_Sky_SunSize`** / **`EFX_Sky_SunIntensity`**: Sun position, angular size and disk glow.
- **`EFX_Sky_ZenithColor`** / **`EFX_Sky_HorizonColor`** / **`EFX_Sky_Turbidity`**: Sky palette and haze density.
- **`EFX_Sky_AerialStrength`** / **`EFX_Sky_AerialStart`** / **`EFX_Sky_AerialEnd`** / **`EFX_Sky_AerialDesaturation`**: Depth-weighted aerial perspective response.

### Shared Groups
- Depth Buffer, Blending, Film Grain, Debanding & Dithering, and Debug follow the established Framework override contract.
- The implementation has no chromatic-aberration, ray-tracing or motion-vector group.

---

## EchelonFX_DepthOfField

*This effect is exclusively responsible for photographic defocus — circle-of-confusion generation, near/far field blur, bokeh simulation and focus control.*

**Implementation selector** — `EFX_DOF_Implementation` — *Implementation*:
0. Fast Defocus — static depth-ramp defocus without per-tap depth sampling (the least expensive mode; the default).
1. Foreground/Background Separated — hard near/far sample classification, occlusion-weighted layers and a near-over-far alpha-over composite.
2. Soft Circle of Confusion — smooth isotropic defocus; taps weighted by their own circle of confusion with soft field classification.
3. Polygonal Bokeh — aperture polygon gather (Hexagon, Triangle, Square, Pentagon, Heptagon, Octagon, Circle), rotation, highlight-aware tap weighting; consumes the shared Depth of Field: Bokeh settings.
4. Anamorphic Bokeh — elliptical anamorphic aperture with highlight-aware tap weighting; consumes the shared Depth of Field: Bokeh settings.
5. Physically-based Bokeh — thin-lens circle-of-confusion formula (the Focal Length and F Number sliders below): the near-side CoC is larger than the far-side at the same out-of-focus distance (the real-lens magnification asymmetry linear ramps miss). Shares the Soft Circle of Confusion kernel geometry and consumes the shared Depth of Field: Bokeh settings.

The former Separable Gaussian DoF implementation (impl 6) was removed; the six kernels above own the selector.

### Depth of Field
- **`EFX_DOF_Implementation`** *(int)* — **Implementation**: Active depth-of-field implementation; all six share the unified control contract, near/far layer pipeline and focus system.
- **`EFX_DOF_Quality`** *(int)* — **Quality**: Sampling fidelity of the defocus kernels (Performance 5 taps, Balanced 9, Quality 13, Ultra 21) sweeping the SAME tier-invariant blur disc - the tiers change the tap density and bokeh ring precision, never the defocus size.
- **`EFX_DOF_Strength`** *(float)* — **Strength**: Master mix between the game image and the defocused result; 0 leaves the image untouched, 1 applies full CoC.
- **`EFX_DOF_Aperture`** *(float)* — **Aperture**: Lens-aperture-style scale on the circle of confusion; 1.0 neutral, 0 closes aperture entirely.
- **`EFX_DOF_Intensity`** *(float)* — **Intensity**: Slope of the circle-of-confusion ramp: how quickly blur grows as depth leaves the focal range.
- **`EFX_DOF_MaxRadius`** *(float)* — **Maximum Blur Radius (Pixels)**: Largest blur radius in pixels, reached at full circle of confusion. The radius is identical at every quality tier (the tiers change the gather tap density inside this disc, never its size).
- **`EFX_DOF_NearBlur`** *(float)* — **Near-Field Blur**: Multiplier on the blur radius inside the near field (closer than the focus plane); 0 keeps foreground sharp (the shipped default — the far field carries the defocus until raised).
- **`EFX_DOF_FarBlur`** *(float)* — **Far-Field Blur**: Multiplier on the blur radius inside the far field (beyond the focus plane); 0 keeps background sharp.
- **`EFX_DOF_BokehHighlightsHeader`** *(int/radio)* — *(inert section label "Depth of Field: Bokeh")*: settings below apply to the shaped-aperture bokeh implementations (Polygonal Bokeh, Anamorphic Bokeh and Physically-based Bokeh).
- **`EFX_DOF_BokehThreshold`** *(float)* — **Bokeh Threshold**: Luminance where highlight-aware bokeh weighting begins; taps brighter contribute more energy.
- **`EFX_DOF_BokehIntensity`** *(float)* — **Bokeh Intensity**: Gain of the highlight-aware bokeh weighting above the Bokeh Threshold (0–4; beyond 1.0 the bokeh grows progressively brighter while the gather stays energy-normalized).
- **`EFX_DOF_BokehScale`** *(float)* — **Bokeh Scale**: Uniform scale on the gather radius (0.5–3.0); bokeh shapes grow or shrink proportionally in both axes without changing the focus or field classification. 1.0 neutral.
- **`EFX_DOF_BokehSharpness`** *(float)* — **Bokeh Sharpness**: Concentrates the gather's energy into the strongly defocused taps so bokeh discs read as crisp, defined shapes; 0 = the default soft filmic profile, 1 = the strongest edge concentration (the coverage signal is untouched).
- **`EFX_DOF_BokehTintMode`** *(int/combo)* — **Bokeh Tint Mode**: Color mode of the shaped bokeh discs, resolved through the centralized EchelonFX preset table (the same table the Volumetric Fog / Dust palettes and the Virtual Lights emission colors use) — Natural (the subtle warm-neutral cast real optical bokeh carries) / Chroma (couples the disc tint to the pixel's own light-source chromaticity through the local luminance-normalized estimate, with no neighborhood fetch) / Source (the default: each tap's own scene color) / Warm / Cold (the shared suite-wide palette) / Custom (the gathered highlight discs multiplied by the Bokeh Tint color; the general defocus blur keeps the source color). The tint applies only to the highlight discs' excess. Used by Polygonal, Anamorphic and Physically-based Bokeh.
- **`EFX_DOF_BokehTint`** *(float3/color)* — **Bokeh Tint**: The custom tint applied to the bokeh shapes while Bokeh Tint Mode is Custom; the default matches the Natural preset's warm-neutral cast, so Custom starts exactly where Natural is.
- **`EFX_DOF_PolygonalBokehHeader`** *(int/radio)* — *(inert section label "Depth of Field: Polygonal Bokeh")*: settings below apply to the Polygonal Bokeh implementation only.
- **`EFX_DOF_BokehShape`** *(int)* — **Bokeh Shape**: Aperture polygon of the Polygonal Bokeh implementation (Hexagon / Triangle / Square / Pentagon / Heptagon / Octagon / Circle).
- **`EFX_DOF_BokehRotation`** *(float)* — **Bokeh Rotation (Degrees)**: Rotation of the Polygonal Bokeh aperture polygon. Ignored by other implementations.
- **`EFX_DOF_OpticalVignette`** *(float)* — **Optical Vignette**: Polygonal Bokeh (and Physically-based Bokeh with a non-Circle shape) - the cat's-eye real-lens edge darkening, blending continuously from the undarkened ring at 0 toward the full cosine-fourth plus occlusion model at 2.0.
- **`EFX_DOF_AnamorphicBokehHeader`** *(int/radio)* — *(inert section label "Depth of Field: Anamorphic Bokeh")*: settings below apply to the Anamorphic Bokeh implementation only.
- **`EFX_DOF_Anamorphic`** *(float)* — **Anamorphic Stretch**: Horizontal elongation of the Anamorphic Bokeh aperture ellipse (1.0 = round). The effective squeeze ratio is stretch^1.5 (e.g. 2.42:1 at the default 1.8, 8:1 at 4.0, 22.6:1 at the maximum 8.0). For a cinema 2x anamorphic squeeze, set to approximately 1.6. Ignored by other implementations.
- **`EFX_DOF_AnamorphicSpread`** *(float)* — **Anamorphic Spread**: Anamorphic Bokeh only — how much the stretch grows with distance from the screen center; values beyond 1.0 extrapolate into a hard center-to-edge transition (compacting the shapes toward the edge profile, clamped).
- **`EFX_DOF_AnamorphicAlignment`** *(float)* — **Anamorphic Alignment**: Anamorphic Bokeh only — how much the anamorphic ellipse axis rotates toward the screen-center radial direction.
- **`EFX_DOF_AnamorphicMode`** *(int)* — **Anamorphic Mode**: Anamorphic Bokeh only — the anamorphic stretch mode (Uniform Stretch / Cinematic Radial).
- **`EFX_DOF_PhysicalBokehHeader`** *(int/radio)* — *(inert section label "Depth of Field: Physically-based Bokeh")*: settings below apply to the Physically-based Bokeh implementation only; the shared Depth of Field: Bokeh settings above apply to it as well.
- **`EFX_DOF_FocalLength`** *(float)* — **Focal Length (100mm units)**: Physically-based Bokeh only — lens focal length in hundreds of millimeters (1.0 = 100mm).
- **`EFX_DOF_FNumber`** *(float)* — **F Number (f-stops)**: Physically-based Bokeh only — lens f-number (aperture ratio); lower = wider aperture = larger CoC.

### Focus System
- **`EFX_DOF_Autofocus`** *(bool)* — **Autofocus**: Continuously resolve the focus plane from the scene depth instead of the Focus distance slider; 9-point near-biased depth ring.
- **`EFX_DOF_AutofocusTarget`** *(float2)* — **Autofocus Target**: Screen point (normalized coordinates) the autofocus ring samples around.
- **`EFX_DOF_AutofocusSpread`** *(float)* — **Autofocus Spread**: Radius of the autofocus depth ring in normalized screen units; 0 samples exactly the target point.
- **`EFX_DOF_MouseFocus`** *(bool)* — **Mouse-Driven Focus**: Relocate the autofocus target to the current mouse position each frame (requires Autofocus).
- **`EFX_DOF_FocusSmoothing`** *(float)* — **Focus Smoothing**: Temporal behavior of the focus plane (frame-rate-independent one-pole filter in reciprocal-depth space); 0 snaps, higher glides.
- **`EFX_DOF_FocusDepth`** *(float)* — **Focus Distance**: Manual focus plane in ReShade normalized linearized depth (0 = near, 1 = far).
- **`EFX_DOF_FocusRange`** *(float)* — **Focal Range**: Depth span around the focus plane that stays sharp; beyond it the CoC ramps toward max radius.
- **`EFX_DOF_NearRange`** *(float)* — **Near Focal Range**: Depth span on the camera side that stays sharp; 0 follows the shared Focal range slider.
- **`EFX_DOF_FarRange`** *(float)* — **Far Focal Range**: Depth span on the far side that stays sharp; 0 follows the shared Focal range slider.

### Blending
- **`EFX_DOF_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, uses its own Blend mode and Opacity instead of the framework globals.
- **`EFX_DOF_Blend`** *(int)* — **Blend Mode**: Composite method for the depth-of-field layer (Normal, Add, Screen, … Hard Mix).
- **`EFX_DOF_Opacity`** *(float)* — **Opacity**: Final mix between the game image and the composited depth of field.

### Chromatic Aberration
- **`EFX_DOF_OverrideCA`** *(bool)* — **Override Chromatic Aberration**: When enabled, uses its own CA values instead of the framework globals.
- **`EFX_DOF_CA`** *(int)* — **Chromatic Aberration**: Lens-fringe style applied only where the depth of field is actually utilized (the focus system's CoC gate × layer coverage × the active field's Near/Far-Field Blur multiplier, folded into the shared depth-range band); every DoF implementation routes all five styles through the shared `EFX_CA_Fringe`, so each selection produces its own distinct fringe everywhere.
- **`EFX_DOF_CAStrength`** *(float)* — **CA Strength**: Displacement magnitude of the selected chromatic-aberration style; 0 disables.
- **`EFX_DOF_CAStreakAxis`** *(float/slider)* — **CA Streak Axis**: Anamorphic Bokeh (Implementation 4) only — an additive horizontal streak component stacked ON TOP of whichever CA implementation is selected when Override Chromatic Aberration is enabled (all five styles keep their own distinct fringe; the streak enhances them additively along the anamorphic squeeze axis, sharing the resolved strength/spread and the same far-field gate). Range 0.5–4; 2.0 (the default) reproduces the shipped horizontal squeeze strength.

### Film Grain

- **`EFX_DOF_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_DOF_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_DOF_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_DOF_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_DOF_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_DOF_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_DOF_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_DOF_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_DOF_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, uses its own Depth Buffer values instead of the framework globals.
- **`EFX_DOF_DepthLayer`** *(int)* — **Depth Range**: Limits where the effect renders, in ReShade normalized linearized depth (Full Screen / Foreground / Midground / Background / Midground+Background / Custom Range).
- **`EFX_DOF_DepthNear`** *(float)* — **Near Depth Layer**: Near culling point for the Custom Range preset (0 = near plane).
- **`EFX_DOF_DepthFar`** *(float)* — **Far Depth Layer**: Far culling point for the Custom Range preset (1 = far plane / sky).
- **`EFX_DOF_DepthCull`** *(float)* — **Culling Softness**: Width of the smooth transition at both culling points; 0 = hard step.

### Debanding & Dithering
- **`EFX_DOF_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses its own DD values instead of the framework globals.
- **`EFX_DOF_DebandMode`** *(int)* — **Debanding System**: Per-effect counterpart of the framework's debanding system selector (Off / Standard / Advanced).
- **`EFX_DOF_DebandStrength`** *(float)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull this effect's output toward the local average.
- **`EFX_DOF_DebandThreshold`** *(float)* — **Banding Detection Threshold**: In LSB units of the resolved output bit depth.
- **`EFX_DOF_DebandSampling`** *(int)* — **Sampling Quality**: Per-effect counterpart of the framework's sampling quality selector (Performance/Balanced/Quality/Ultra/Global).
- **`EFX_DOF_DitherMode`** *(int)* — **Dithering System**: Per-effect counterpart of the framework's dithering system selector (Off / Ordered / Blue Noise).
- **`EFX_DOF_DitherStrength`** *(float)* — **Dithering Strength**: 1.0 is the classic full-scale dither (±0.5 LSB).
- **`EFX_DOF_OutputBitDepth`** *(int)* — **Output Bit Depth**: Per-effect counterpart of the framework's output bit depth selector (Auto / 6/8/10/16-bit).

### Debug
- **`EFX_DOF_Debug`** *(int)* — **Debug View**: Diagnostic views (Normal, Split Screen A/B, Raw Effect, Absolute Difference, Signed Contribution, Depth Buffer, Circle of Confusion / Depth, Near Layer, Far Layer, Near/Far Classification, Focus Target & Depth, Banding Detection, Debanding Contribution, Dithering Signal).

---


**Integrated Sky Atmosphere:** the Depth of Field group includes the analytic sky gradient, sun disk and aerial-perspective controls. Atmosphere is applied to source samples before the near/far gathers, so the sky and horizon participate in the same focus and blur pipeline.
## EchelonFX_AdaptiveLens

*Scene-adaptive optical phenomena — three independent toggle-led feature groups (Lens Dirt, Lens Flare, Lens Vignette) plus inherent adaptive lens-sprite collections, all driven by existing scene illumination only (no bloom/synthesized energy).*

AdaptiveLens carries multiple selectors across its feature groups.

**Quality selector** — `EFX_AL_Quality` — *Quality*:
0. Performance — 1-tap source-mask neighborhood.
1. Balanced — 5-tap source-mask neighborhood.
2. Quality — 9-tap source-mask neighborhood.
3. Ultra — 13-tap source-mask neighborhood.
4. Global — follows the shared quality level of the Framework.

Diffusion/streak/flare/Chapman chains are not quality-scaled.

**Dirt Texture selector** (appears twice — once per dirt pathway) — `EFX_AL_AmbientDirtTexture` / `EFX_AL_DirtTexture` — *Dirt Texture*:
0. Cosmic Dirty Lens Flare Overlay — shipped catalog position 0.
1. Dirty Lens Grunge Overlay — shipped catalog position 1.
2. Prismatic Cracked Lens Flare — shipped catalog position 2.
3. Prismatic Grime Lens Overlay — shipped catalog position 3.
4. Cinematic Grime and Rainbow Lens Flare — user-added catalog entry.
5. Cracked Lens in Prismatic Shadows — user-added catalog entry.
6. Dusty Lens in Cinematic Light — user-added catalog entry.
7. Neon Bokeh Through Grimy Glass — user-added catalog entry.
8. Scratched Lens Prism in the Dark — user-added catalog entry.

Each pathway selects its own grime independently. Catalog source: `EchelonFX_DirtCatalog.fxh`; user PNGs in `Textures/EchelonFX/LensDirt` append after the shipped nine.

**Color Tint Mode selector** (per pathway) — `EFX_AL_AmbientDirtTintMode` / `EFX_AL_DirtTintMode` — *Color Tint Mode*, resolved through the centralized EchelonFX preset table with the pathway-specific Texture option leading:
0. Texture — uses this layer's dirt texture's own RGB (default; Color Response blends it toward a soft 50% luminance lift).
1. Natural — the warm lens-grime tone every dirt layer shares (the same value the Dirt Tint defaults to).
2. Chroma — couples the tint to the light's dominant chromaticity (the ambient pathway couples to the diffused bright field's chroma, the modulation pathway to the pixel's own chroma — each pathway's original Scene Chroma behavior, preserved).
3. Source — multiplies the dirt by the pixel's raw source color (the dirt inherits the scene's light level and hue).
4. Warm / 5. Cold — the shared suite-wide golden-warm and cold-morning palette.
6. Custom — uses the Dirt Tint color below directly.

**Flare Geometry selector** — `EFX_AL_FlareGeometry` — *Flare Geometry* (shared, in the Flare Sprite subgroup; applied once to the combined Ghost + Chapman field; gated by Use Flare Sprite):
0. Circular — verbatim behavior (uniform 1.0 factor; default).
1. Hexagonal — casts a 6-ray aperture pattern.
2. Pentagonal — casts a 5-ray aperture pattern.
3. Octagonal — casts an 8-ray aperture pattern.
4. Star (Full) — star pattern honoring the Rays slider (full bilateral rays).
5. Rectangular — 4-ray axis-aligned pattern.
6. Star (Half) — half star pattern (honors Rays slider).
7. Cross + — plus-shaped cross aperture.
8. Cross x — x-shaped cross aperture.

Pattern is shared by the combined Ghost + Chapman field and rotates with the Sprite Rotation / Rotation Speed animation; shapes redistribute only — never adds light. The **Rays** slider (`EFX_AL_FlareRays`, 4–12 in steps of 2) feeds the two Star geometries.

**Streak Tint Mode selector** — `EFX_AL_AnamorphicTintMode` — *Streak Tint Mode*, resolved through the centralized EchelonFX preset table:
0. Natural — classic cool anamorphic blue (multi-layer coating wavelength response; default — the color the mode has always carried).
1. Chroma — couples the tint to the streak's own gathered light chroma (the dominant light source driving the streak).
2. Source — keeps the gated source's own hue (hue-preserving gate output).
3. Warm — the warm halide variant of vintage single-coated lenses (the shared suite-wide Warm palette).
4. Cold — the shared suite-wide cold-morning palette.
5. Custom — uses the Streak Tint color below.

**Vignette Model selector** — `EFX_AL_VignetteModel` — *Vignette Model*:
0. Mechanical (Lens Barrel) — barrel's physical occlusion of off-axis rays; linear transmission ramp, 1 inside inner radius, reaching floor at Radius, transition width set by Softness.
1. Sensor (Cosine-Fourth) — sensor-plane irradiance law; brightness falls as cos⁴ of incident angle, implemented as smooth (1+r²)⁻² falloff that never reaches zero.
2. Combined — multiplies both (the physically complete lens; default).

All three consume the same Radius/Softness/Shape controls and the same Strength master.

**Blend Mode** (23 modes: Normal / Add / Screen / Multiply / Overlay / Soft Light / Hard Light / Difference / Lighten / Darken / Color Dodge / Color Burn / Exclusion / Hue / Saturation / Color / Luminosity / Linear Burn / Linear Dodge / Vivid Light / Linear Light / Pin Light / Hard Mix). **Chromatic Aberration** (None / RGB Shift / Radial Zoom / Spectral Fringe / Lens Profile / Spectral Dispersion). **Depth Range** (Full Screen / Foreground / Midground / Background / Midground + Background / Custom Range). **Debanding System / Sampling Quality / Dithering System / Output Bit Depth / Debug View** mirror the framework contract (see the Framework entry for item lists).

### Adaptive Lens
- **`EFX_AL_Enable`** *(bool)* — **Enable Adaptive Lens**: Master switch; off bypasses all optical features + shared CA (composite degrades to source), Debanding still runs via its own Override; on enables per-feature Use toggles for any layered combination.
- **`EFX_AL_Quality`** *(int/combo)* — **Quality**: Computational fidelity of optical sampling — source-mask neighborhood taps (1/5/9/13); chains not quality-scaled; Global follows framework.
- **`EFX_AL_DirtPresenceGain`** *(float/slider)* — **Dirt Presence Gain**: Sensitivity of the lens presence mask to the dirt layers — where the local Override systems (CA fringe, grain, DD, blend region) land around the lens dirt and how quickly they reach full strength. Range 1–128, step 1, default 27 (the former fixed gain, re-exposed). Neutral while every lens feature or every Override toggle is off.
- **`EFX_AL_FlarePresenceGain`** *(float/slider)* — **Flare Presence Gain**: Sensitivity of the lens presence mask to the flare sprite (the sprite's diffused luminance amplified by this gain decides where the local Override systems land around the flare). Range 0.5–16, step 0.5, default 4 (the former fixed gain, re-exposed). Neutral while every lens feature or every Override toggle is off.

### Lens Dirt
- **`EFX_AL_DirtAmbientHeader`** *(int/radio)* — *(inert section label "Lens Dirt: Ambient Dirt")*: ambient pathway's own instance of the unified dirt framework; no effect on image.
- **`EFX_AL_UseAmbientDirt`** *(bool)* — **Use Ambient Dirt**: Toggles ambient dirt pathway (quadratic bright-pass + 12× 9-tap Gaussian diffusion at 1/16 res + smart-weight gate + 4-step lens accumulation + Light Intensity screen blend); flares interact with its dirt when on.
- **`EFX_AL_AmbientDirtTexture`** *(int/combo)* — **Dirt Texture**: Ambient layer's own dirt texture (catalog); shipped nine at 0–8, user PNGs append.
- **`EFX_AL_AmbientDirtSharpness`** *(float/slider)* — **Dirt Texture Sharpness**: Ambient dirt texture sharpness/softness (+ sharpen via unsharp residual, − soften toward blurred neighborhood, 0 native); bounded reweighting.
- **`EFX_AL_AmbientDirtInvertH`** *(bool)* — **Invert Dirt Horizontally**: Mirrors ambient dirt texture mapping horizontally (samples at 1−u); pure remapping.
- **`EFX_AL_AmbientDirtInvertV`** *(bool)* — **Invert Dirt Vertically**: Mirrors ambient dirt texture mapping vertically (samples at 1−v); pure remapping.
- **`EFX_AL_AmbientDirtTintMode`** *(int/combo)* — **Color Tint Mode**: Source of the ambient dirt tint, resolved through the centralized preset table — Texture / Natural / Chroma / Source / Warm / Cold / Custom (Texture default; Chroma couples to the diffused bright field's chroma).
- **`EFX_AL_AmbientDirtTint`** *(float3/color)* — **Dirt Tint**: Ambient custom dirt tint for Custom Tint mode (warm lens-grime hue default).
- **`EFX_AL_AmbientDirtColorAdaptation`** *(float/slider)* — **Color Adaptation**: The ambient layer's chroma adaptation — progressively couples the resolved dirt tint toward the scene's dominant light-source chromaticity (the shared `EFX_VCore_DominantChroma` ring, fetched once per pixel and shared with the modulation layer), keeping the tint's own luminance; works on top of any Color Tint Mode (unlike the Chroma mode, which replaces the tint). 0 (the default) keeps the resolved tint. Range 0–1.
- **`EFX_AL_AmbientDirtColorResponse`** *(float/slider)* — **Color Response**: Blend of the selected tint into the ambient dirt color; 0 keeps the texture's own color, 1 fully adopts the tint (both tinted modes).
- **`EFX_AL_AmbientDirtCoverage`** *(float/slider)* — **Coverage**: Ambient dirt coverage multiplier at fetch; 0 pattern vanishes, 1 full.
- **`EFX_AL_AmbientDirtOverlay`** *(float/slider)* — **Dirt Texture Overlay**: Blend strength of dirt overlay vs bright-field modulation; 0 modulate the field, 1 raw texture overlay.
- **`EFX_AL_AmbientDirtInt`** *(float/slider)* — **Dirt Intensity**: Gain on dirt-driven bright-field terms; 0 disables those accumulation terms.
- **`EFX_AL_AmbientDirtGate`** *(float/slider)* — **Bright-Pass Gate**: Brightness threshold subtracted from quadratic bright-pass in diffusion; higher suppresses more of the field.
- **`EFX_AL_AmbientDirtLightInt`** *(float/slider)* — **Light Intensity**: Screen-blend factor frame vs dirt/bright-field composite; >1 extrapolates (the magnitude chain); 0 bypasses the whole ambient-dirt pathway (diffusion chain, lens accumulation and the flare grime occlusion).
- **`EFX_AL_AmbientDirtLensThresh`** *(float/slider)* — **Dirt Lens Threshold**: Smart-weight gate ceiling max(1.8·this − (brightField·centerProximity)⁴, 0); governs where lens light field stays visible.
- **`EFX_AL_AmbientDirtLensInt`** *(float/slider)* — **Dirt Lens Intensity**: Linear gain of smart weight; saturates at 0.85 ceiling.
- **`EFX_AL_DirtModulationHeader`** *(int/radio)* — *(inert section label "Lens Dirt: Dirt Modulation")*: modulation pathway's own instance of the unified dirt framework; no effect on image.
- **`EFX_AL_UseLensDirt`** *(bool)* — **Use Dirt Modulation**: Toggles the scene-adaptive dirt modulation pathway (source-mask coverage attenuation + the light-driven tinted Dirt Texture Overlay).
- **`EFX_AL_DirtTexture`** *(int/combo)* — **Dirt Texture**: Modulation layer's own dirt texture (catalog); each pathway selects independently.
- **`EFX_AL_DirtSharpness`** *(float/slider)* — **Dirt Texture Sharpness**: Modulation dirt texture sharpness/softness (+ sharpen, − soften, 0 native); bounded reweighting.
- **`EFX_AL_DirtInvertH`** *(bool)* — **Invert Dirt Horizontally**: Mirrors modulation dirt texture mapping horizontally; pure remapping.
- **`EFX_AL_DirtInvertV`** *(bool)* — **Invert Dirt Vertically**: Mirrors modulation dirt texture mapping vertically; pure remapping.
- **`EFX_AL_DirtTintMode`** *(int/combo)* — **Color Tint Mode**: Source of the modulation dirt tint, resolved through the centralized preset table — Texture / Natural / Chroma / Source / Warm / Cold / Custom (Texture default; Chroma couples to the pixel's own chroma).
- **`EFX_AL_DirtTint`** *(float3/color)* — **Dirt Tint**: Modulation custom dirt tint for Custom Tint mode (warm lens-grime hue default).
- **`EFX_AL_DirtColorAdaptation`** *(float/slider)* — **Color Adaptation**: The modulation layer's chroma adaptation — the same shared `EFX_VCore_ColorAdaptation` coupling toward the scene's dominant light chromaticity, riding this layer's own slider. 0 (the default) keeps the resolved tint. Range 0–1.
- **`EFX_AL_DirtColorResponse`** *(float/slider)* — **Color Response**: Blend of the selected tint into the modulation dirt color (shapes the visible Dirt Texture Overlay); 0 keeps the texture's own color, 1 fully adopts the tint.
- **`EFX_AL_DirtCoverage`** *(float/slider)* — **Coverage**: Modulation dirt coverage multiplier at fetch; 0 pattern vanishes (attenuates nothing), 1 full.
- **`EFX_AL_DirtOverlay`** *(float/slider)* — **Dirt Texture Overlay**: Light-driven dirt texture overlay visibility (scales with scene light presence, zero floor in darkness); 0 pure modulation, 1 full overlay.
- **`EFX_AL_LightLocalThreshold`** *(float/slider)* — **Light Local Threshold**: Brightness threshold below which overlay contributes nothing (only brighter regions get overlay); 0.3 default; neutral to ambient pathway.
- **`EFX_AL_DirtStrength`** *(float/slider)* — **Dirt Modulation Strength**: How strongly coverage attenuates frame; 0 no attenuation/overlay (overlay follows this too), 1 full.
- **`EFX_AL_DirtThreshold`** *(float/slider)* — **Source Sensitivity**: Luminance threshold for source mask driving dirt visibility; 0 whole frame eligible, higher = bright regions only.
- **`EFX_AL_DirtAmbient`** *(float/slider)* — **Atmospheric Response**: Dirt response to wider light field (the 5/9/13-tap quality-scaled neighborhood average) vs per-pixel local; 0 clear air, 1 heavy atmosphere; at Performance the average degrades to the per-pixel mask for both the attenuation drive and the overlay's light response.

### Lens Flare
- **`EFX_AL_FlareSpriteHeader`** *(int/radio)* — *(inert section label "Lens Flare: Flare Sprite")*: the initial Lens Flare subgroup — the SHARED sprite system for the Ghost Flares and Chapman Flare categories; no effect on image.
- **`EFX_AL_UseFlareSprite`** *(bool)* — **Use Flare Sprite**: Toggles the shared flare sprite for Ghost Flares + Chapman Flare: one sprite resolves from the combined field (never two different sprites at once); off passes the flare fields unmasked. The Anamorphic Flares category keeps its own sprite independently.
- **`EFX_AL_SpriteBrightness`** *(float/slider)* — **Sprite Brightness**: Brightness multiplier of the shared sprite (0–2.0); 1.0 neutral, 0 suppresses the flare field, 2 doubles it.
- **`EFX_AL_StarburstPulsation`** *(float/slider)* — **Starburst Pulsation**: Amplitude of the slow brightness breathing swell (±50% at full); default 0 = steady (bit-identical).
- **`EFX_AL_StarburstFlickering`** *(float/slider)* — **Starburst Flickering**: Amplitude of the fast atmospheric-turbulence micro-flicker (±10% at full); default 0 = steady (bit-identical).
- **`EFX_AL_StarburstRange`** *(float/slider)* — **Starburst Range**: Amplitude of the spatial motion (radial drift, zoom pulsation, ray contrast pulsation); default 0 = none (bit-identical).
- **`EFX_AL_LightShaftIntensity`** *(float/slider)* — **Shaft Intensity**: Strength of the light shafts (0–2.0, default 0 = disabled): volumetric zoom-blur rays of the SCENE pulled toward the frame's tracked brightest source, applied as the tracking screen blend in its HDR-safe headroom form (the rays add light bounded by each pixel's remaining brightness headroom, so the blinding flare core never folds into a dark spot) and gated by the flare sprite's visibility.
- **`EFX_AL_LightShaftScale`** *(float/slider)* — **Shaft Scale**: The zoom-blur ray emphasis (the tracking Scale, 1–10, default 2.0): how far each ray tap reaches toward the tracked brightest source; longer rays create more prominent volumetric shafts.
- **`EFX_AL_LightShaftCurve`** *(float/slider)* — **Shaft Curve**: The power curve applied to the ray brightness, in exponential (stop) form — the effective pow exponent is exp2(Curve), so 0 is the linear ray field, higher values darken the rays and increase contrast (sharper, more defined shafts) and negative values lift and soften them; 1.0 (the default) = the balanced 2×-contrast setting, −4 the softest extreme (1/16 exponent), +4 the densest extreme (16 exponent).
- **`EFX_AL_ShaftDispersion`** *(float/slider)* — **Shaft Dispersion**: Chromatic dispersion of the light shafts (0–1, default 0 = the neutral white reference shaft): the ray ends drift cool (blue reaches farther, red falls short) while the shaft core stays neutral — the chromatic look of real volumetric lens scattering.
- **`EFX_AL_ShaftClarity`** *(float/slider)* — **Shaft Highlights**: Creates highlights on objects blocking the flare shafts (the streaks that wrap around an occluder's silhouette), boosting the resolved shaft intensity at depth-discontinuity edges through the shared `EFX_Highlight_` core — independent of Shaft Intensity; 0 (the default) = no edge boost, 1.0 the maximum. Range 0–1.
- **`EFX_AL_ShaftHighlightSpread`** *(float/slider)* — **Shaft Highlight Spread**: Extends the highlight radius around occluder boundaries by widening the depth-edge detection kernel (an SSS-like outward bleed); 0 keeps the 1-pixel cross kernel (the 0–2 range saturates at 1 = tripled radius). Same kernel law as the per-light Highlight Spread of Virtual Lights.
- **`EFX_AL_ShaftHighlightThickness`** *(float/slider)* — **Shaft Highlight Thickness**: Dilates the shaft-highlight band outward from the occluder's silhouette (the sub-surface-scatter band width): a second, wider depth-edge cross is max'd into the detection, so the full-strength highlight extends up to 3x farther around the occluder while the base cross keeps the crisp detection. 0 (the default) keeps the verbatim band (the dilation fetches never execute). Same kernel law as the per-light Highlight Thickness of Virtual Lights. Range 0–1.
- **`EFX_AL_ShaftHighlightScattering`** *(float/slider)* — **Shaft Highlight Scattering**: Softens the highlight edges (SSS-like diffusion) by widening the edge-shaping transition; 0 (the default) keeps the hard step, higher values apply a wider smoothstep feather. Same control as the per-light Highlight Scattering of Virtual Lights. Range 0–2.
- **`EFX_AL_ShaftHighlightOcclusion`** *(float/slider)* — **Shaft Highlight Occlusion**: Selects which side of the occluder's silhouette the highlight lands on — 0.5 (the default) the default both-sides band; 1.0 the occluder's own rim (the sub-surface-scatter / rim-light read); 0.0 the background side (the bounced-light / light-wrap read), with continuous blends between. Same control as the per-light Highlight Occlusion of Virtual Lights. Range 0–1.
- **`EFX_AL_ShaftHighlightGloss`** *(float/slider)* — **Shaft Highlight Gloss**: The energy concentration of the highlight — 0.5 (the default) the neutral linear concentration; 1.0 tight glossy specular beads (a bounded exponent of 4); 0.0 a broad diffuse bounce wash (an exponent of 0.25). Same control as the per-light Highlight Gloss of Virtual Lights. Range 0–1.
- **`EFX_AL_ShaftHighlightBloom`** *(float/slider)* — **Shaft Highlight Bloom**: The highlight's independent BLOOM lobe — a wide, soft secondary glow AROUND the main highlight band (bounced surface lighting / light wrap): a far-ring depth probe (up to 5x the detection radius) shaped into a heavily feathered band at half the main band's energy ceiling, landing on the same silhouette side as the Occlusion selection and fading with the same Depth Bias / Depth Falloff suppression; 0 (the default) no bloom lobe (the far-ring fetches never execute), 1.0 the widest glow. Same kernel law as the per-light Highlight Bloom of Virtual Lights. Range 0–1.
- **`EFX_AL_ShaftHighlightBlur`** *(float/slider)* — **Shaft Highlight Blur**: The highlight band's independent spatial BLUR — a diagonal ring (up to 3x the detection radius) averaged with the axial edge response (the 8-neighbor isotropic mean), so the band diffuses like light scattered through a frosted medium (the sub-surface diffusion read): the peak softens and the extent widens. Blur softens the band's spatial profile; Scattering softens its intensity transition; Thickness extends it at full strength. 0 (the default) keeps the crisp axial detection (the diagonal fetches never execute). Same kernel law as the per-light Highlight Blur of Virtual Lights. Range 0–1.
- **`EFX_AL_ShaftHighlightDepthBias`** *(float/slider)* — **Shaft Highlight Depth Bias**: The depth where the shaft-highlight suppression begins (normalized linearized depth): highlights ride at full strength up to this depth and fade beyond it; 0.0 (the default) starts the fade from the camera plane.
- **`EFX_AL_ShaftHighlightDepthFalloff`** *(float/slider)* — **Shaft Highlight Depth Falloff**: The span of the shaft-highlight fade, measured from the Depth Bias above (a smoothstep from bias to bias + falloff, so the highlights fade to zero over exactly this depth span); 1.0 (the default) completes the fade across the full remaining depth range.
- **`EFX_AL_ShaftOcclusionThickness`** *(float/slider)* — **Shaft Occlusion Thickness**: Occluder thickness of the shaft depth-occlusion gather in normalized view depth (the GTAO Occluder Thickness unit); the gather auto-activates whenever this is greater than 0 — there is no separate toggle (0 disables the gather entirely).
- **`EFX_AL_ShaftOcclusionDensity`** *(float/slider)* — **Shaft Occlusion Density**: Distance falloff of the shaft depth-occlusion gather (exponential units); active whenever Shaft Occlusion Thickness is greater than 0.
- **`EFX_AL_ShaftResponse`** *(float/slider)* — **Shaft Response**: How strongly the object-blocking ghosting tracking rays react to movement and to the starburst animations; 0 (the default) = fully static ghosting rays (the entire modulation block is skipped, uniform-coherent); higher values add a bounded per-pixel phase-jittered organic response (the streaks breathe in contrast and reach with the starburst envelope, gain a bounded edge-boost swing, and sit slightly out of phase).
- **`EFX_AL_ShaftNearDepthFloor`** *(float/slider)* — **Shaft Near Depth Floor**: Depth cutoff for the GHOSTING TRACKING RAYS ONLY (the around-occluder edge streaks — NOT the shaft highlights, the diffuse rays or the flare sprite): pixels shallower than this normalized linearized depth contribute no ghosting, so subtitles and near-plane UI stop tracking the flare (a fixed 0.02 softness feathers the boundary); 0.0 (the default) disables the gate.
- **`EFX_AL_SpriteTintMode`** *(int/combo)* — **Sprite Tint Mode**: Color mode of the shared flare sprite, resolved through the centralized preset table — Natural / Chroma / Source / Warm / Cold / Custom (Natural is the sprite's tailored warm flare glow; Chroma couples to the flare-driving field's chroma; Source default keeps the sprite texture's own color).
- **`EFX_AL_SpriteTint`** *(float3/color)* — **Sprite Tint**: The custom tint applied while Sprite Tint Mode is Custom Tint; default warm flare orange.
- **`EFX_AL_FlareGeometry`** *(int/combo)* — **Star Geometry**: The SHARED aperture geometry of the flare sprite (applied once to the combined Ghost + Chapman field): Circular = the uniform 1.0 factor (bit-identical), Hexagonal/Pentagonal/Octagonal/Rectangular cast fixed ray patterns, Star honors the Rays slider; gated by Use Flare Sprite.
- **`EFX_AL_FlareRays`** *(int/slider)* — **Star Rays**: The shared ray count (4–12 in steps of 2) for the Star (Half)/(Full) geometries of the Star Geometry selector; ignored by the fixed-ray geometries.
- **`EFX_AL_FlareGhostHeader`** *(int/radio)* — *(inert section label "Lens Flare: Ghost Flares")*: configures the Ghost Flares category; no effect on image.
- **`EFX_AL_UseLensFlare`** *(bool)* — **Use Ghost Flares**: Toggles the Ghost Flares category (19-ghost data-driven layout, threshold-gated displaced samples, power-law radial spacing, gradient-disc falloff, per-RGB weights), masked by the shared flare sprite.
- **`EFX_AL_GhostSharpness`** *(float/slider)* — **Flare Sharpness**: Shapes the ghost layout's gradient-disc edge (+ tighter/crisper, − more diffuse, 0 the verbatim linear falloff).
- **`EFX_AL_GhostIntensity`** *(float/slider)* — **Ghost Flare Intensity**: Power of the ghost layout (min 0.2).
- **`EFX_AL_GhostThreshold`** *(float/slider)* — **Ghost Flare Threshold**: Min brightness to cast a ghost (subtractive gate max(0, lum−threshold)).
- **`EFX_AL_FlareChapmanHeader`** *(int/radio)* — *(inert section label "Lens Flare: Chapman Flare")*: configures the Chapman Flare category; no effect on image.
- **`EFX_AL_ChapmanEnable`** *(bool)* — **Use Chapman Flare**: Toggles the Chapman Flare category (extrapolating chromatic ghost chain + halo ring + per-channel dispersion + 1/count normalization; samples the two-level defocused source field), masked by the shared flare sprite.
- **`EFX_AL_ChapmanSharpness`** *(float/slider)* — **Flare Sharpness**: Scales the chain's per-channel spectral spread via exp2 of the negated value (+ converge/crisper, − disperse farther, 0 the verbatim dispersion) — inverted from the retired Flare Softness.
- **`EFX_AL_ChapmanThreshold`** *(float/slider)* — **Chapman Threshold**: Brightness QUALIFICATION for which light sources may cast Chapman ghosts (normalized ramp, 0.7–1.0); never dims the lenses themselves — visibility is the Chapman Intensity alone (which follows this control).
- **`EFX_AL_ChapmanIntensity`** *(float/slider)* — **Chapman Intensity**: The chain's final visibility gain (0–500, default 10), fully detached from the threshold; the former Chapman Emphasis multiplier is consolidated here. 0 suppresses the category. Values beyond the former 100.0 maximum give a more prominent, luminous Chapman flare.
- **`EFX_AL_ChapmanCount`** *(int/slider)* — **Chapman Count**: Number of ghost replicas in chain (1–20); chain normalized by 1/count.
- **`EFX_AL_ChapmanDispersal`** *(float/slider)* — **Chapman Dispersal**: Distance between successive ghosts; extrapolates past center for j·Dispersal > 1 (mirrored-ghost chain).
- **`EFX_AL_ChapmanHaloSize`** *(float/slider)* — **Chapman Halo Size**: Displacement of curved halo toward screen center, chromatically weighted at 2.5× ghost dispersion (zero-vector guarded).
- **`EFX_AL_ChapmanDefocus`** *(float/slider)* — **Chapman Defocus**: Defocus of chain source field (two-ring disc + 3× heavy field); structured sources melt progressively into soft chromatic blobs; 0 sharp, 1 strongest.
- **`EFX_AL_ChapmanDispersion`** *(float3/slider)* — **Chapman Dispersion**: Per-RGB displacement of each ghost's channel (spectral fringing); halo uses 2.5×; same three values = achromatic.
- **`EFX_AL_FlareAnamorphicHeader`** *(int/radio)* — *(inert section label "Lens Flare: Anamorphic Flares")*: rebuilt on the FFT-diffraction-spike streak foundation; no effect on image.
- **`EFX_AL_UseAnamorphic`** *(bool)* — **Use Anamorphic Flares**: Toggles the Anamorphic Flares category (Sobol-jittered sinc diffraction kernel of a rectangular/slit aperture, squared, per-channel DC-normalized over the 20-pair bilateral grid); no Flare Geometry — the cross-section comes from the Spread pass.
- **`EFX_AL_AnamorphicStreaks`** *(int/slider)* — **Streak Count**: Number of diffraction blades (1 = single streak, 2 = cross, 6 = cinema 6-ray star, 16 = dense; each blade = full bilateral line).
- **`EFX_AL_AnamorphicSourceThreshold`** *(float/slider)* — **Source Threshold**: Bright-source gate (hue-preserving per-channel excess, smoothstepped); 0.85 effective floor with adaptive ramp so pure white always saturates.
- **`EFX_AL_AnamorphicSourceSize`** *(float/slider)* — **Streak Source Size**: Dimensions of the light sources casting streaks (8-direction disc dilation, isotropic in pixels; 0 = pixel itself, 1 ≈ 20px at 1080p, 2 ≈ 40px; range 0–2).
- **`EFX_AL_AnamorphicDepthFloor`** *(float/slider)* — **Near Depth Floor**: The ANAMORPHIC-ONLY near-depth floor below which light sources are suppressed from casting streaks (near lights and near-depth UI never spawn streaks; the Ghost and Chapman flares are unaffected); 0 (the default) disables the gate (bit-identical).
- **`EFX_AL_AnamorphicIntensity`** *(float/slider)* — **Streak Intensity**: The streak's visibility gain (0–32), fully detached from the Source Threshold (the threshold qualifies sources; this scales visibility — the Chapman Intensity/Threshold separation); 0 = output zero (field stays alive for diagnostics).
- **`EFX_AL_AnamorphicLength`** *(float/slider)* — **Streak Length**: Soft-bounded sinc radial envelope scale (exp2(10−10·Length)); 0 narrowest (clamps), 1 full 1/r reach across screen, beyond 1.0 the tap-span cap extends proportionally up to the 4.0 maximum (up to ~3900px at 1080p; range 0–4).
- **`EFX_AL_AnamorphicSharpness`** *(float/slider)* — **Streak Stretch**: Controls the horizontal stretching of the individual bokeh deposits along the streak axis (0–1; higher stretches them until they blend into one continuous streak, lower keeps them compact) and the sinc-argument frequency grid-matched to the forward pass; higher = tighter core, lower = softer; also governs cross-section thickness on both axes.
- **`EFX_AL_AnamorphicWidth`** *(float/slider)* — **Streak Width**: Soft-knee on the effective radius; 0 sharp/well-formed, higher blurrier/wider (range 0–4) — the cross-section pass's span-matched horizontal bridge (the same Width mapping as the forward pass) keeps the deposits one continuous compacted streak, and Width above 1.0 extends the tap-span cap for both passes.
- **`EFX_AL_AnamorphicRatio`** *(float/slider)* — **Streak Ratio**: Streak compaction and stretch (−2…1): positive stretches the streak along its axis; negative compacts the tap deposits so the flare shapes merge into one continuous line (0 = natural spacing with a slight gap; −2 = tight compaction).
- **`EFX_AL_AnamorphicRotation`** *(float/slider)* — **Streak Rotation**: Spike axis angle (Rotation·TAU; 0 horizontal, 0.25 vertical, 0.5 mirrored horizontal, 0.75 mirrored vertical).
- **`EFX_AL_AnamorphicRinging`** *(float/slider)* — **Streak Ringing**: Concentric intensity ringing frequency (x-ray halo rings); 0 none, 1 = exp2(9)−1 = 511 in cosine argument.
- **`EFX_AL_AnamorphicSpectral`** *(float/slider)* — **Streak Spectral**: Per-channel spectral phase shift (green 1×, blue 2×, red 0×); 0 achromatic, 1 full spectral separation.
- **`EFX_AL_AnamorphicTintMode`** *(int/combo)* — **Streak Tint Mode**: Streak chroma mode, resolved through the centralized preset table — Natural / Chroma / Source / Warm / Cold / Custom (Natural default = the classic anamorphic blue; Chroma couples to the streak's gathered light chroma; Warm = the shared suite-wide Warm palette).
- **`EFX_AL_AnamorphicTint`** *(float3/color)* — **Streak Tint**: Custom streak tint for Custom Tint mode (classic anamorphic blue default).

### Lens Vignette
- **`EFX_AL_UseVignette`** *(bool)* — **Use Lens Vignette**: Toggles optical edge falloff layered between dirt and flare composite; mechanical + sensor models; adaptive to dirt/flare; flare lands on top of vignetted image.
- **`EFX_AL_VignetteModel`** *(int/combo)* — **Vignette Model**: Optical falloff model — Mechanical (barrel occlusion ramp) / Sensor (cosine-fourth) / Combined (default).
- **`EFX_AL_VignetteStrength`** *(float/slider)* — **Strength**: Master vignette strength; 0 bypass, 1 full falloff (Combined corner ≈ 0.1 at default Radius); Adaptive Response sliders modulate further.
- **`EFX_AL_VignetteRadius`** *(float/slider)* — **Radius**: The vignette's reach. Oval form (Shape 0): reach on the corner-normalized radial metric (metric = 1.0 at screen corners for every aspect); Mechanical = outer radius, Sensor = scales falloff start. Rounded-rectangle form (Shape > 0): the clear rectangle's size AND corner curvature — smaller = smaller/sharper corners, toward 1.0 = larger/rounder approaching the oval.
- **`EFX_AL_VignetteSoftness`** *(float/slider)* — **Softness**: Width of mechanical falloff transition as fraction of Radius; 0 hard edge, 1 full reach from center.
- **`EFX_AL_VignetteShape`** *(float/slider)* — **Shape**: The boundary form (0–1): 0 = the oval (the aspect-corrected ellipse touching all edges, bit-identical); 1 = the rounded rectangle whose corner curvature follows the Radius — either a rectangular or an oval appearance; intermediate values blend the two forms. The former signed ellipse-squash semantic is retired (asymmetric shaping is the per-side sliders' own reach controls).
- **`EFX_AL_VignetteCornerRadius`** *(float/slider)* — **Corner Radius**: The corner curvature of the rounded-rectangle form (active when Shape is above 0): 0 = sharp box corners, 1 = fully rounded (the Radius-driven curvature); ignored by the oval form (Shape 0).
- **`EFX_AL_UseVignetteAnimation`** *(bool)* — **Enable Lens Vignette Animation**: Toggle the temporal Shape/Softness modulation (the boundary breathes between the oval and the rounded rectangle, the falloff softens and sharpens); off by default (static vignette).
- **`EFX_AL_VignetteAnimSpeed`** *(float/slider)* — **Animation Speed**: How fast the Shape and Softness oscillate (0 frozen – 2 fast; the two oscillate at 1.0x and 1.3x the speed so the motion never repeats identically).
- **`EFX_AL_VignetteAnimShape`** *(float/slider)* — **Shape Oscillation**: Amplitude of the Shape oscillation between the oval and the rounded-rectangle form (0 = none, the default).
- **`EFX_AL_VignetteAnimSoftness`** *(float/slider)* — **Softness Oscillation**: Amplitude of the Softness oscillation between a hard edge and a soft spread (0 = none, the default).
- **`EFX_AL_UseMouseVignetteAnim`** *(bool)* — **Enable Mouse Speed Response**: The animation amplitude responds to the mouse position's distance from the screen center (the hand-held-camera look); requires Enable Lens Vignette Animation.
- **`EFX_AL_MouseVignetteAnimStrength`** *(float/slider)* — **Mouse Response Strength**: How strongly the mouse distance boosts the animation amplitude (0 = no boost; 1 = the amplitude doubles at maximum mouse distance).
- **`EFX_AL_VignetteSideLeft`** *(float/slider)* — **Left Side**: The left edge's own reach on the shared 0-based scale (0–3): 0 = no darkening from the left edge (invisible there); 1.0 = the neutral shared falloff; above 1.0 = the darkening extends further inward. Set all four to the same value for a synchronized reach.
- **`EFX_AL_VignetteSideRight`** *(float/slider)* — **Right Side**: The right edge's own reach on the shared 0-based scale (0–3); same shaping from the right edge.
- **`EFX_AL_VignetteSideTop`** *(float/slider)* — **Top Side**: The top edge's own reach on the shared 0-based scale (0–3); increasing the value moves the vignette further downward from the top edge.
- **`EFX_AL_VignetteSideBottom`** *(float/slider)* — **Bottom Side**: The bottom edge's own reach on the shared 0-based scale (0–3); increasing the value shifts the vignette further upward from the bottom edge.
- **`EFX_AL_VignetteResponseHeader`** *(int/radio)* — *(inert section label "Lens Vignette: Adaptive Response")*: couples vignette to other Lens features; no effect on image.
- **`EFX_AL_VignetteDirtResponse`** *(float/slider)* — **Lens Dirt Response**: How much grime presence lifts vignette locally (dirt scatters barrel-occluded light back); bidirectional — vignette multiplies dirt image before flare; requires a dirt pathway.
- **`EFX_AL_VignetteFlareResponse`** *(float/slider)* — **Lens Flare Response**: How much flare brightness lifts vignette locally (glare raises corner exposure); bidirectional — flare lands on top of vignetted image; requires a flare category.

### Blending
- **`EFX_AL_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, use this effect's own Blend/Opacity instead of framework globals; preset-stored values kept.
- **`EFX_AL_Blend`** *(int/combo)* — **Blend Mode**: Composite method for the optical layer (23 modes — Normal + classic per-channel + Photoshop separable + W3C non-separable).
- **`EFX_AL_Opacity`** *(float/slider)* — **Opacity**: Final mix between the game image and the composited optical result.

### Chromatic Aberration
- **`EFX_AL_OverrideCA`** *(bool)* — **Override Chromatic Aberration**: When enabled, use this effect's own CA values instead of framework globals; feature groups carry no dispersion except Chapman chain's own.
- **`EFX_AL_CA`** *(int/combo)* — **Chromatic Aberration**: Centralized EchelonFX CA style (None / RGB Shift / Radial Zoom / Spectral Fringe / Lens Profile / Spectral Dispersion); the fringe applies only where the lens effects actually contribute (the optical layer's presence gate).
- **`EFX_AL_CAStrength`** *(float/slider)* — **CA Strength**: Centralized EchelonFX chromatic-aberration strength.

### Film Grain

- **`EFX_AL_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_AL_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_AL_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_AL_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_AL_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_AL_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_AL_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_AL_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_AL_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, use this effect's own Depth values instead of framework globals; preset-stored values kept.
- **`EFX_AL_DepthLayer`** *(int/combo)* — **Depth Range**: Limits where effect renders in linearized depth (Full Screen default = no depth fetch; effect is depth-independent by default).
- **`EFX_AL_DepthNear`** *(float/slider)* — **Near Depth Layer**: Near culling point for Custom Range preset (0 = near plane); ignored by other presets.
- **`EFX_AL_DepthFar`** *(float/slider)* — **Far Depth Layer**: Far culling point for Custom Range preset (1 = far plane/sky); ignored by other presets.
- **`EFX_AL_DepthCull`** *(float/slider)* — **Culling Softness**: Width of smooth transition at both culling points; 0 hard step, larger feathers boundaries.

### Debanding & Dithering
- **`EFX_AL_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, use this effect's own DD values instead of framework globals; all below apply only while enabled.
- **`EFX_AL_DebandMode`** *(int/combo)* — **Debanding System**: Per-effect debanding — Off / Standard (one pass) / Advanced (two passes, second at doubled radius).
- **`EFX_AL_DebandStrength`** *(float/slider)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull output toward local average.
- **`EFX_AL_DebandThreshold`** *(float/slider)* — **Banding Detection Threshold**: LSB units of resolved output bit depth; samples within this distance count as banding, beyond preserved as detail.
- **`EFX_AL_DebandSampling`** *(int/combo)* — **Sampling Quality**: Per-effect sampling quality — Performance/Balanced (4 taps, 1 iter) / Quality/Ultra (8 taps, 2 iter) / Global.
- **`EFX_AL_DitherMode`** *(int/combo)* — **Dithering System**: Per-effect dithering — Off / Ordered (8×8 Bayer) / Blue Noise (framework-shared high-pass-ranked tile).
- **`EFX_AL_DitherStrength`** *(float/slider)* — **Dithering Strength**: 1.0 = classic full-scale dither (±0.5 LSB of resolved output bit depth).
- **`EFX_AL_OutputBitDepth`** *(int/combo)* — **Output Bit Depth**: Auto (runtime macro detection) or manual 6/8/10/16-bit override.

### Debug
- **`EFX_AL_Debug`** *(int/combo)* — **Debug View**: Diagnostic views (14 entries) — 0–5 shared EchelonFX contract, 6–10 AdaptiveLens-specific (Source Mask, Ambient Dirt Field, Lens Flare, Anamorphic Streak, Lens Vignette), 11–13 shared Debanding/Dithering.

---

## EchelonFX_VolumetricFog

*Screen-space volumetric fog: a depth-driven atmospheric layer that fades the scene toward a fog color following four technically distinct density models, with an opt-in screen-space path-traced light layer (the Ray Tracing group) additive to every model, time-driven atmospheric motion and an optional light pulse.*

**Implementation selector** — `EFX_Fog_Implementation` — *Implementation*:
0. Distance Fog — exponential extinction over linearized depth (fog amount 1 − exp(−d′ · density)); the baseline per-pixel fog. d′ is the curve-shaped normalized depth span pow(spanPos, fogCurve).
1. Homogeneous Fog — Koschmieder-style extinction where the density is the exponent of a power law over the fog span (thin = steep exponent hugging the far plane, thick = shallow exponent flooding the frame), plus a highlight-protection mask that lets bright pixels keep their glow through the haze.
2. Depth Band Fog — a soft fog slice between two depths through the shared `EFX_DepthBandMask` rules (near-plane skip, far-plane skip, transition clamped to half the band width, zero width selects nothing).
3. Scattered Fog — bounded golden-angle spiral diffusion of bright scene color around each pixel, depth-gated per tap so silhouettes do not bleed; the scattered light becomes the fog's luminance, producing the classic "lights glowing through haze" look without light shafts.

The opt-in path-traced light layer (the Ray Tracing group below) is additive to every base density model: jittered depth-screened rays collect the in-scattered scene light and absorb it through the Beer-Lambert body through the shared estimator family in `Core/EchelonFX_RayTracing.fxh` (the `EFX_RT_VolumetricMarchRay` march core, the `EFX_RT_VolumetricPathTraceRay` bounded multiple-scattering path tracer and the `EFX_RT_HybridVolumetricRay` analytic merge serve the fog and the volumetric dust). The former God Rays implementation was removed (a post-processing light shaft belongs outside this fog-only effect).

### Volumetric Fog
The single primary group carries every effect-specific section as a radio header subgroup (the Volumetric Dust element-group parity): the shared selectors and scene responses first, then the Spatial Response, Structure, Lighting, Color and Animation sections.
- **`EFX_Fog_Implementation`** *(int)* — **Implementation**: Fog density model (Distance / Homogeneous / Depth Band / Scattered).
- **`EFX_Fog_Quality`** *(int)* — **Quality**: Processing fidelity; the Scattered Fog spiral samples 4/8/12/16 across the tiers and the path-traced layer ladders rays 2/2/3/4 and steps 3/4/6/8; the three analytic implementations are loop-free.
- **`EFX_Fog_PositionSpace`** *(int/combo)* — **Positioning Space**: The coordinate space the fog's noise fields (the atmospheric motion and the organic boundaries) are positioned in — the shared EchelonFX Positioning Space contract (the centralized `EFX_Spatial_` family, the same three spaces the Volumetric Dust Positioning Space selector and the Virtual Lights Position Space combos offer). Items: View Space (Camera-Relative) — the default, the depth-anchored noise phase (bit-identical to the default behavior); World Space (Motion-Anchored) — the noise domains reconstruct the pixel's lateral view position and compensate the published camera motion through `EFX_Spatial_WorldOffset` scaled by the Camera Movement Response (the safe degradation to the uncompensated read while the provider is not publishing or the vector is untrusted); Screen Space (Display-Fixed) — the noise keys on the display coordinates (no depth parallax, no camera reaction).
- **`EFX_Fog_AtmosphericPerspective`** *(float/slider)* — **Atmospheric Perspective**: Depth-shaped scattering response (the Volumetric Dust principles) — the fog's luminous scattering glow builds toward the far end of the fog span (the aerial-perspective law) while the fog body keeps its extinction shape. 0 (the default, bit-identical) keeps the response depth-uniform. Range 0–1.
- **`EFX_Fog_SceneLuminanceAdaptation`** *(float/slider)* — **Scene Luminance Adaptation**: How strongly the fog adapts to the scene's tone-mapped brightness (the shared `EFX_VCore_SceneLumaAdapt` core both Volumetric Dust elements consume) — dark scenes have less visible fog, bright scenes more; 0 (the default, bit-identical) disables the adaptation. Range 0–1.
- **`EFX_Fog_SpatialHeader`** *(int/radio)* — *(inert section label "Volumetric Fog: Spatial Response")*: the setting below shapes the fog's spatial response — how strongly the noise fields follow the World Space (Motion-Anchored) positioning of the centralized Positioning Space control above.
- **`EFX_Fog_CameraResponse`** *(float/slider)* — **Camera Movement Response**: How strongly the fog's noise fields follow the World Space (Motion-Anchored) positioning — only active while Positioning Space is World Space; 1.0 (the default) applies the full camera-motion compensation (world-anchored pattern), 0 collapses to the uncompensated view-space read, intermediate values compensate at a proportionally reduced rate. The shared positioning component's far-field damping and sub-pixel ease-in apply on top; inert in View Space and Screen Space. Range 0–1.
- **`EFX_Fog_StructureHeader`** *(int/radio)* — *(inert section label "Volumetric Fog: Structure")*: the settings below shape the fog body — its master strength, extinction density, shared radius and the span and response of every density model.
- **`EFX_Fog_Strength`** *(float)* — **Strength**: Master fog strength: final blend between scene and fogged result; 0 = neutral (computation skipped entirely, the documented bypass).
- **`EFX_Fog_Density`** *(float)* — **Fog Density**: Base extinction density; Distance/Scattered scales exponential falloff, Homogeneous moves extinction exponent, Depth Band interior fill, the path-traced layer's optical depth. 0 disables.
- **`EFX_Fog_Radius`** *(float)* — **Fog Radius**: The shared fog radius, in screen pixels, for every implementation that gathers light across the frame — the Scattered Fog spiral disk, the Ray Tracing layer's anchor disk and the Ambient Color Response ring (the former dedicated Scatter Radius control, now shared). The analytic per-pixel models treat the gather radius as neutral.
- **`EFX_Fog_FogStart`** *(float)* — **Fog Start**: Linearized depth where the fog begins; Depth Band near boundary.
- **`EFX_Fog_FogEnd`** *(float)* — **Fog End**: Linearized depth where the fog reaches full density; Depth Band far boundary.
- **`EFX_Fog_FogCurve`** *(float)* — **Fog Curve**: Shape of the extinction response; 1 = linear, above 1 concentrates fog toward far end.
- **`EFX_Fog_EdgeProtection`** *(float)* — **Edge Protection**: Protects scene structure from the fog (Scattered depth gate, Depth Band boundary softness, Homogeneous highlight protection; Distance is neutral).

#### Volumetric Fog: Lighting (radio header section inside the primary group)
- **`EFX_Fog_Scattering`** *(float)* — **Scattering Intensity**: In-scattered radiance intensity — how brightly the fog glows from scattered scene light; 0 = extinction only.
- **`EFX_Fog_BrightnessThreshold`** *(float)* — **Brightness Threshold**: Scene luminance threshold above which pixels illuminate the fog.
- **`EFX_Fog_LightResponse`** *(float)* — **Luminance Response**: How strongly the fog responds to scene brightness near illuminated areas.
- **`EFX_Fog_Anisotropy`** *(float)* — **Anisotropy**: Henyey-Greenstein phase asymmetry (positive = forward scattering, negative = back scattering, 0 = isotropic).

#### Volumetric Fog: Color (radio header section inside the primary group)
- **`EFX_Fog_ColorScattering`** *(float)* — **Color Scattering**: How much the scattered scene light tints the fog color.
- **`EFX_Fog_GlowGain`** *(float/slider)* — **Glow Gain**: Output gain of the two additive glow terms — the Scattered model's diffused scene light and the path-traced layer's collected radiance (default 1.5). 0 removes the additive glow entirely, keeping only the scattering tint; higher pushes a pronounced light-shaft read. Range 0–4, step 0.05, default 1.5; the two terms stay coupled exactly as the implementation composes them.
- **`EFX_Fog_AmbientColorResponse`** *(float)* — **Ambient Color Response**: How much the fog color derives from the ambient environmental light (the fixed-radius 9-tap ring + fine 4-tap ring, isotropic in pixels) instead of the manual color; 0 = manual.
- **`EFX_Fog_AtmosphericTint`** *(float/slider)* — **Atmospheric Tint**: The fog's aerial-perspective COLOR drift — as depth grows the fog color drifts toward the shared aerial palette (a cool, desaturated morning-haze tone) at its own luminance, through the shared `EFX_VCore_AtmosphericTint` law; independent of the Atmospheric Perspective intensity control (which shapes the luminous scattering). The response builds from mid-depth toward the far plane; 0 (the default) keeps the resolved color. Range 0–1.
- **`EFX_Fog_Saturation`** *(float)* — **Saturation**: Chroma shaping of the resolved fog body color; 1.0 neutral, below 1 desaturates toward gray, above 1 exaggerates (the full [0, 2] range is honored).
- **`EFX_Fog_ColorPreset`** *(int/combo)* — **Color Preset**: The fog color, resolved through the centralized EchelonFX preset table — Natural / Chroma / Source / Warm / Cold / Custom (Natural default: the fog's own tailored misty blue-grey; Chroma couples to the pixel's own light-source chromaticity through the local `EFX_VCore_LocalChroma` estimate (no neighborhood fetch); Source applies the pixel's source scene color; Warm/Cold the shared suite-wide palette).
- **`EFX_Fog_CustomColor`** *(float3/color)* — **Color**: The fog's color (used when the Color Preset is Custom); the default matches the fog's Natural preset, so Custom starts exactly where Natural is.
- **`EFX_Fog_ColorAdaptation`** *(float/slider)* — **Color Adaptation**: The fog's chroma adaptation — progressively couples the resolved fog color toward the scene's dominant light-source chromaticity (the shared `EFX_VCore_DominantChroma` ring, gathered only while this control is above 0), keeping the fog color's own luminance; works on top of any Color Preset. 0 (the default) keeps the resolved color. Range 0–1.
- **`EFX_Fog_Humidity`** *(float)* — **Humidity**: Adds a baseline haze floor and softens the density curve.
- **`EFX_Fog_Visibility`** *(float)* — **Visibility**: Scales in-scattered radiance without changing optical depth.

#### Volumetric Fog: Animation (radio header section inside the primary group)
- **`EFX_Fog_WindEnable`** *(bool)* — **Enable Fog Motion**: The atmospheric motion — temporally modulates the shared fog parameters (Density patches, Start/End boundary breathing, Curve response warping); the noise domain anchors through the Positioning Space selection (the depth-anchored phase in View Space, the motion-compensated lateral domain in World Space, the display-keyed phase in Screen Space) and derives exclusively from the fog's own shared settings.
- **`EFX_Fog_WindBehavior`** *(int)* — **Motion Behavior**: Behavioral variation layers (Drift / Drift + Turbulence / Drift + Gusts / Drift + Turbulence + Gusts).
- **`EFX_Fog_WindSpeed`** *(float)* — **Motion Speed**: Temporal velocity of the motion field and the gust fronts; 0 slows to base floor.
- **`EFX_Fog_WindStrength`** *(float)* — **Motion Strength**: Overall intensity level of the atmospheric motion; 0 = uniform fog, 1 = full field.
- **`EFX_Fog_WindTurbulence`** *(float)* — **Turbulence**: Amplitude of the turbulence layer; how strongly decorrelated noise octaves domain-warp the motion field (behaviors 1 and 3 only).
- **`EFX_Fog_WindGusts`** *(float)* — **Gusts**: Amplitude of the gust layer; periodic temporal density pulses that push the fog apart (behaviors 2 and 3 only).
- **`EFX_Fog_BoundaryIrregularity`** *(bool)* — **Enable Organic Boundaries**: Noise modulates the fog start/end per pixel, creating wavy, irregular edges; the noise follows the Positioning Space selection (depth-keyed in View Space, motion-compensated in World Space, display-keyed in Screen Space).
- **`EFX_Fog_BoundaryNoiseScale`** *(float)* — **Boundary Noise Scale**: Spatial frequency of the boundary irregularity noise.
- **`EFX_Fog_BoundaryNoiseStrength`** *(float)* — **Boundary Noise Strength**: Amplitude of the per-pixel boundary wobble.
- **`EFX_Fog_BoundaryDriftSpeed`** *(float)* — **Boundary Drift Speed**: Temporal drift speed of the boundary noise (independent of the wind system).
- **`EFX_Fog_PulseEnable`** *(bool)* — **Enable Light Pulse**: Brightens the fog layer periodically in a configurable color, weighted by local fog amount.
- **`EFX_Fog_PulseInterval`** *(float)* — **Pulse Interval**: Period of the pulsation in seconds.
- **`EFX_Fog_PulseDepth`** *(float)* — **Pulse Depth**: Amplitude of the pulsation: how far the fog brightens toward the Pulse Color at each pulse peak.
- **`EFX_Fog_PulseColor`** *(float3)* — **Pulse Color**: Color of the pulsing light added to the fog layer.

### Ray Tracing
- **`EFX_Fog_OverrideRT`** *(bool)* — **Override Ray Tracing**: Enables the screen-space path-traced fog layer regardless of the framework global (the override IS the enable — there is no separate local enable). While off, the framework's global Enable Ray Tracing master switch governs and the shared Ray Length / Camera Field of View / Temporal Jitter / Jitter Pattern are inherited from the framework.
- **`EFX_Fog_RTImplementation`** *(int)* — **Implementation**: Screen-Space Path March (the reference PT-fog methodology — uniform strides toward the anchor, Beer-Lambert transmittance integration, depth-screened in-scatter collection) / Exponential-Stride Path March (the shared exponential stride front-loads the near-origin optical depth, extending the reach in the same bounded budget) / Long-Range Scatter Rays (a 2.5x reach with a receiver-front-loaded quadratic stride and a reduced ray count — broad long-range light transport) / Volumetric Path Tracing (the genuine volumetric path tracer — a bounded multiple-scattering ladder on top of the primary march, Russian-roulette scattering events driven by the Scattering Albedo control below, each event sampling a Henyey-Greenstein secondary direction and tracing a short depth-screened secondary segment) / Hybrid Screen-Space + Volumetric (the screen-space march merged with the closed-form analytic single-scatter integral along the view ray, phase-shaped by Anisotropy and weighted by the Hybrid Weight control).
- **`EFX_Fog_RTRayLength`** *(float)* — **Ray Length**: Shared ray march reach multiplier of the path-traced layer (inherited from the framework while the override is off).
- **`EFX_Fog_RTCameraFOV`** *(float)* — **Camera Field of View**: Shared approximate vertical field of view for the layer's view-space reconstruction.
- **`EFX_Fog_RTTemporalJitter`** *(bool)* — **Temporal Jitter**: Shared stochastic decorrelation toggle (frame-stable off, golden-ratio phase decorrelation on).
- **`EFX_Fog_RTJitterPattern`** *(int)* — **Jitter Pattern**: Interleaved Gradient / Blue Noise phase source.
- **`EFX_Fog_RTAdvancedHeader`** *(int/radio)* — *(inert section label "Ray Tracing: Advanced")*: implementation-specific advanced parameters below — the march tuning plus the volumetric path tracer's scattering parameters (Scattering Albedo for the Volumetric Path Tracing implementation, Hybrid Weight for the Hybrid implementation).
- **`EFX_Fog_RTStepLength`** *(float)* — **March Step Length**: Beer-Lambert integration granularity of the path rays (1.0 keeps the reference integration).
- **`EFX_Fog_RTOcclusionBias`** *(float)* — **Occlusion Shell Thickness**: Depth-shell thickness of the path rays' occlusion test in normalized linearized depth.
- **`EFX_Fog_RTScatteringAlbedo`** *(float)* — **Scattering Albedo**: Single-scattering albedo of the Volumetric Path Tracing implementation — the per-step probability that a ray scatters (a Henyey-Greenstein secondary direction is sampled and a short depth-screened secondary segment traced) instead of passing straight through; 0 disables the scattering ladder entirely (the estimator collapses to the plain screen-space march). Applies only while Volumetric Path Tracing is selected. Range 0–1, step 0.05, default 0.5.
- **`EFX_Fog_RTHybridWeight`** *(float)* — **Hybrid Weight**: Merge weight of the Hybrid Screen-Space + Volumetric implementation — how much of the layer's radiance comes from the analytic single-scatter integral (phase-shaped by Anisotropy, evidence-dimmed by the march's own occlusion) versus the screen-space march evidence; 0 keeps the pure screen-space march, 1.0 adds the full analytic contribution on top. Applies only while Hybrid Screen-Space + Volumetric is selected. Range 0–1, step 0.05, default 0.5.

### Adaptive Sampling
- **`EFX_Fog_OverrideAS`** *(bool)* — **Override Adaptive Sampling**: Routes the sampling policy to the local selection; the policy scales the Scattered Fog spiral budget and the Ray Tracing path-march budgets (the analytic implementations are loop-free and unaffected).
- **`EFX_Fog_SamplingPolicy`** *(int)* — **Sampling Policy**: Fixed Quality / Frame-Time Guard (ReShade's last-frame time scales the budget).
- **`EFX_Fog_TargetFrameTimeMs`** *(float)* — **Target Frame Time (Ms)**: Frame budget (ms) at which the frame-time guard starts reducing the sample budgets.
- **`EFX_Fog_MinimumBudgetRatio`** *(float)* — **Minimum Sample Budget Ratio**: Lower bound on the spiral and path-march budgets under frame-time pressure (clamped 0.25–1.0).

### Blending
- **`EFX_Fog_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, uses its own Blend mode and Opacity instead of the framework globals.
- **`EFX_Fog_Blend`** *(int)* — **Blend Mode**: Composite method for the fog layer (Normal, Add, Screen, … Hard Mix); no blend mode generates additional luminous energy.
- **`EFX_Fog_Opacity`** *(float)* — **Opacity**: Final mix between the game image and the composited fog result.

### Film Grain
- **`EFX_Fog_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_Fog_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_Fog_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_Fog_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_Fog_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_Fog_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_Fog_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_Fog_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_Fog_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, uses its own Depth Buffer values instead of the framework globals.
- **`EFX_Fog_DepthLayer`** *(int)* — **Depth Range**: Limits where the fog renders, in ReShade normalized linearized depth (Full Screen / Foreground / Midground / Background / Midground+Background / Custom Range).
- **`EFX_Fog_DepthNear`** *(float)* — **Near Depth Layer**: Near culling point for the Custom Range preset (0 = near plane).
- **`EFX_Fog_DepthFar`** *(float)* — **Far Depth Layer**: Far culling point for the Custom Range preset (1 = far plane / sky).
- **`EFX_Fog_DepthCull`** *(float)* — **Culling Softness**: Width of the smooth transition at both culling points; 0 = hard step.

### Debanding & Dithering
- **`EFX_Fog_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses its own DD values, scoped to the fog presence (the strengths scaled by where the fog actively contributes). While off, the composite passes through untouched — the framework's own full-screen DebandDither pass has already applied the shared global systems exactly once.
- **`EFX_Fog_DebandMode`** *(int)* — **Debanding System**: Per-effect counterpart of the framework's debanding system selector (Off / Standard / Advanced); fog gradients are especially banding-prone.
- **`EFX_Fog_DebandStrength`** *(float)* — **Debanding Strength**: Per-effect counterpart of the framework's debanding strength slider.
- **`EFX_Fog_DebandThreshold`** *(float)* — **Banding Detection Threshold**: In LSB units of the resolved output bit depth.
- **`EFX_Fog_DebandSampling`** *(int)* — **Sampling Quality**: Per-effect counterpart of the framework's sampling quality selector for the debanding neighborhood.
- **`EFX_Fog_DitherMode`** *(int)* — **Dithering System**: Per-effect counterpart of the framework's dithering system selector (Off / Ordered / Blue Noise).
- **`EFX_Fog_DitherStrength`** *(float)* — **Dithering Strength**: 1.0 is the classic full-scale dither (±0.5 LSB).
- **`EFX_Fog_OutputBitDepth`** *(int)* — **Output Bit Depth**: Per-effect counterpart of the framework's output bit depth selector (Auto / 6/8/10/16-bit).

### Debug
- **`EFX_Fog_Debug`** *(int)* — **Debug View**: Diagnostic views (Normal, Split Screen A/B, Raw Effect, Absolute Difference, Signed Contribution, Depth Buffer, Fog Amount, Fog Color, Animation Signal — the light pulse, Motion Field — the atmospheric motion signal, Banding Detection, Debanding Contribution, Dithering Signal, Path-Traced Light — the RT layer's collected radiance with its occlusion dimming, black while the layer is disabled).

---

## EchelonFX_VolumetricDust

*EchelonFX | Volumetric Dust — screen-space volumetric dust and airborne particles in 3D view space, streamlined to two distinct elements deployed individually or as a single-pass composite: Dust Haze (the fine clinging fog that gathers around bright scene areas) and Dust Motes (hash-cell 3D particles with wander, glint and a spawn/hold/fade lifecycle). Each element owns its complete visual system in its own group (Dust Haze / Dust Mote, each with dedicated Lighting, Color and Animation subgroups below). Depth-aware (view-space reconstruction, atmospheric perspective, per-element march distances), scene-luminance aware (dark scenes have less visible dust), adaptive to scene lighting (no virtual light generation), and complemented by an opt-in screen-space path-traced light layer. Ships `enabled = false`.*

**Implementation selector** — `EFX_Dust_Implementation` — *Implementation*:
0. Dust Haze — the fine clinging haze alone (the light-shaft glow).
1. Dust Motes — the 3D particle element alone (hash-cell motes with lifecycle, wander and glint).
2. Haze + Motes (Composite) — both elements in one shared single-pass march (one view ray, independent per-element transmittances so neither element occludes the other's radiance).

### Volumetric Dust
- **`EFX_Dust_Implementation`** *(int/combo)* — **Implementation**: Which dust elements run (see above); each element's complete visual system lives in its own group below (Dust Haze / Dust Mote, each carrying its Spatial Response, Structure, Noise Field / Sprite & Lifecycle, Lighting, Color and Animation sections as radio header subgroups inside the group).
- **`EFX_Dust_Quality`** *(int/combo)* — **Quality**: March fidelity — the volume march runs 8/12/16/20 steps from Performance through Ultra; the Ray Tracing layer's ray/step budgets follow the same ladder. Global follows the framework. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_Dust_PositionSpace`** *(int/combo)* — **Positioning Space**: The coordinate space the dust's noise field is positioned in — the shared EchelonFX Positioning Space contract (the centralized EFX_Spatial_ family in Core/EchelonFX_RayTracing.fxh, the same three spaces the Virtual Lights Position Space selector offers); both elements follow the selection, and each scales the World Space anchoring through its own Camera Movement Response (in the Dust Haze / Dust Mote groups). Items: View Space (Camera-Relative) — the default, per-step view-space reconstruction through the shared Camera Field of View tangent pair (true depth parallax, translates with the camera); World Space (Motion-Anchored) — the sample positions additionally compensate the published camera-motion field, so the pattern appears anchored to the world (instantaneous per-frame integration, no accumulator; collapses safely to view-space behavior when the provider is not publishing or the vector is untrusted, with a sub-pixel ease-in and a far-field damping riding on top); Screen Space (Display-Fixed) — the lateral axes reconstruct once at the march's reach, so the pattern hangs on the display and never reacts to camera movement while the depth axis still carries the march.
- **`EFX_Dust_AtmosphericPerspective`** *(float/slider)* — **Atmospheric Perspective**: Per-step depth fade of the dust volume — near dust is denser, far dust is sparser (normalized against each element's march distance, the aerial-perspective response); 0 keeps the volume uniform with depth. Range 0–1.
- **`EFX_Dust_SceneLuminanceAdaptation`** *(float/slider)* — **Scene Luminance Adaptation**: How strongly both elements adapt to the scene's tone-mapped brightness — dark scenes have less visible dust, bright scenes more (the dust quiets in the dark instead of glowing artificially); 0 disables the adaptation. Range 0–1.

### Dust Haze
- **`EFX_Dust_Haze_SpatialHeader`** *(int/radio)* — *(inert section label "Dust Haze: Spatial Response")*: the setting below shapes the haze's spatial response — how strongly the element follows the World Space (Motion-Anchored) positioning of the centralized Positioning Space control (the primary group's selector, the shared EFX_Spatial_ contract).
- **`EFX_Dust_Haze_CameraResponse`** *(float/slider)* — **Camera Movement Response**: How strongly the haze's noise field follows the World Space (Motion-Anchored) positioning of the centralized Positioning Space control — only active while Position Space is World Space; 1.0 (the default) applies the full camera-motion compensation (world-anchored), 0 collapses to the view-space behavior (the pattern slides with the camera), intermediate values integrate the motion field at a proportionally reduced rate. The shared positioning component's far-field damping and sub-pixel ease-in apply on top; in View Space and Screen Space the response is inert. Range 0–1.
- **`EFX_Dust_Haze_StructureHeader`** *(int/radio)* — *(inert section label "Dust Haze: Structure")*: the settings below shape the haze body's strength and reach.
- **`EFX_Dust_Haze_Strength`** *(float/slider)* — **Strength**: The haze element's master contribution gate — 0 bypasses the haze entirely (its march steps, density evaluations and transmittance collapse), 1.0 the full haze. Range 0–1.
- **`EFX_Dust_Haze_Density`** *(float/slider)* — **Density**: The haze's base volume density multiplier — its Beer-Lambert extinction scales with it; combined with the Humidity floor of the Dust Haze: Color group. Range 0–2.
- **`EFX_Dust_Haze_MaxDistance`** *(float/slider)* — **Max Distance**: The haze march's maximum view-space reach — how deep into the scene the haze volume extends; in the composite the larger of the two elements' distances sets the shared march length. Range 1–128, step 1.
- **`EFX_Dust_Haze_NoiseHeader`** *(int/radio)* — *(inert section label "Dust Haze: Noise Field")*: the settings below shape the haze's noise field — its scale, its contrast shaping and its dark-scene floor.
- **`EFX_Dust_Haze_NoiseScale`** *(float/slider)* — **Noise Scale**: Spatial frequency of the haze's 3D noise field — small values give broad soft haze banks, large values chop the haze into fine patches. Range 0.01–1.
- **`EFX_Dust_Haze_NoiseStrength`** *(float/slider)* — **Noise Strength**: Amplitude of the haze's noise modulation on its base density. Range 0–1.
- **`EFX_Dust_Haze_ClusterStrength`** *(float/slider)* — **Cluster Strength**: How strongly the upper band of the noise field clusters into denser patches — the dusty clumps inside the general haze. Range 0–1.
- **`EFX_Dust_Haze_DarkFloor`** *(float/slider)* — **Dark Floor**: Minimum haze density so the haze never fully disappears in dark scenes (the floor the noise-modulated density is clamped to from below). Range 0–0.5.

### Dust Haze: Lighting (radio header section inside the "Dust Haze" group)
- **`EFX_Dust_Haze_LightingHeader`** *(int/radio)* — *(inert section label "Dust Haze: Lighting")*: the settings below are the haze element's lighting response chain — the in-scattered radiance intensity, the Beer-Lambert extinction, the scene-brightness gate and response, and the Henyey-Greenstein phase asymmetry (all routed through the shared `EFX_VCore_` lighting subsystem).
- **`EFX_Dust_Haze_Scattering`** *(float/slider)* — **Scattering Intensity**: The haze's in-scattered radiance intensity — how brightly the haze glows from scattered scene light; 0 leaves the haze dark (only extinction, no glow). Range 0–4.
- **`EFX_Dust_Haze_Extinction`** *(float/slider)* — **Extinction**: The haze's Beer-Lambert extinction coefficient — how strongly the haze body darkens the scene behind it; the haze density multiplies this coefficient inside its own transmittance (the haze never dims the motes' radiance). Range 0–2.
- **`EFX_Dust_Haze_BrightnessThreshold`** *(float/slider)* — **Brightness Threshold**: The scene luminance threshold that illuminates the haze — scene pixels brighter than this light the haze up (the brightness gate that concentrates it around light shafts). Range 0–2.
- **`EFX_Dust_Haze_LightResponse`** *(float/slider)* — **Luminance Response**: How strongly the haze responds to scene brightness — at 0 the haze is uniformly visible, at 1 significantly brighter near illuminated areas. Range 0–3.
- **`EFX_Dust_Haze_Anisotropy`** *(float/slider)* — **Anisotropy**: The Henyey-Greenstein phase function asymmetry of the haze's light response — positive forward-scattering, negative back-scattering, 0 isotropic; the Ray Tracing layer's phase-shaped implementations fold the average of both elements' asymmetries into their phase response. Range −0.85–0.85.

### Dust Haze: Color (radio header section inside the "Dust Haze" group)
- **`EFX_Dust_Haze_ColorHeader`** *(int/radio)* — *(inert section label "Dust Haze: Color")*: the settings below are the haze element's palette and color post-process chain (the same shared `EFX_VCore_` color chain both elements consume).
- **`EFX_Dust_Haze_ColorPreset`** *(int/combo)* — **Color Preset**: The haze's dust palette, resolved through the centralized EchelonFX preset table — Natural / Chroma / Source / Warm / Cold / Custom (Natural default: the haze's own tailored warm dust tone; Chroma couples to the pixel's own light-source chromaticity through the local `EFX_VCore_LocalChroma` estimate (no neighborhood fetch); Source applies the pixel's source scene color; Warm/Cold the shared suite-wide palette).
- **`EFX_Dust_Haze_CustomColor`** *(float3/color)* — **Color**: The haze's dust color (used when the Color Preset is Custom); the default matches the haze's Natural preset, so Custom starts exactly where Natural is.
- **`EFX_Dust_Haze_ColorAdaptation`** *(float/slider)* — **Color Adaptation**: The haze' chroma adaptation — progressively couples the resolved haze color toward the scene's dominant light-source chromaticity (the shared `EFX_VCore_DominantChroma` ring, fetched once per pixel while either element's adaptation is above 0), keeping the color's own luminance; works on top of any Color Preset. 0 (the default) keeps the resolved color. Range 0–1.
- **`EFX_Dust_Haze_Saturation`** *(float/slider)* — **Saturation**: Chroma of the resolved haze color — 0 the luma-only gray of the resolved palette, 1 the palette as-is, above 1 exaggerated chroma. Range 0–2.
- **`EFX_Dust_Haze_Humidity`** *(float/slider)* — **Humidity**: Adds a baseline density floor to the haze (a humid, heavy air read) — the floor joins the haze's base Density before the march. Range 0–1.
- **`EFX_Dust_Haze_Visibility`** *(float/slider)* — **Visibility**: Scales the haze's in-scattered radiance after the extinction (the air-clearness read: low visibility = bright dense air, high visibility = clear air with faint haze). Range 0–4.
- **`EFX_Dust_Haze_ColorScattering`** *(float/slider)* — **Color Scattering**: Luminance-preserving scattering tint — drives the haze color's brightness with the local haze light (the pixel's own luminance) while keeping its chroma offsets, so bright sources genuinely tint the haze around them. Range 0–1.
- **`EFX_Dust_Haze_AmbientColorResponse`** *(float/slider)* — **Ambient Color Response**: Blends the haze color toward a bounded wide-radius ambient estimate of the environment (an 8-tap pixel-isotropic ring around the pixel) so the haze inherits the environment's chroma and illumination; 0 keeps the pure palette. Range 0–1.
- **`EFX_Dust_Haze_AtmosphericTint`** *(float/slider)* — **Atmospheric Tint**: The haze' aerial-perspective COLOR drift toward the shared aerial palette with depth, through the shared `EFX_VCore_AtmosphericTint` law; independent of the Atmospheric Perspective control (which shapes the per-step density and size fade). 0 (the default) keeps the resolved color. Range 0–1.

### Dust Haze: Animation (radio header section inside the "Dust Haze" group)
- **`EFX_Dust_Haze_AnimationHeader`** *(int/radio)* — *(inert section label "Dust Haze: Animation")*: the settings below are the haze element's atmospheric motion chain (the shared `EFX_VCore_ComputeWind` core both elements consume).
- **`EFX_Dust_Haze_WindEnable`** *(bool)* — **Enable Dust Motion**: Master switch of the haze's atmospheric motion — the wind advects the haze's noise field through the volume (temporal + scene-depth anchored, so the motion does not shift with the camera). On by default.
- **`EFX_Dust_Haze_WindBehavior`** *(int/combo)* — **Motion Behavior**: The haze motion's behavior layers — Drift (the baseline temporal + depth-anchored advection) / Drift + Turbulence (a domain warp of the motion field) / Drift + Gusts (periodic density pulses) / Drift + Turbulence + Gusts.
- **`EFX_Dust_Haze_WindSpeed`** *(float/slider)* — **Motion Speed**: Rate of the haze's drift and of its turbulence/gust phases. Range 0–2.
- **`EFX_Dust_Haze_WindStrength`** *(float/slider)* — **Motion Strength**: Amplitude of the haze's motion — the wind offset's reach and the density breathing the motion induces. Range 0–1.
- **`EFX_Dust_Haze_WindTurbulence`** *(float/slider)* — **Turbulence**: Strength of the turbulence domain warp (behaviors 1 and 3 only). Range 0–1.
- **`EFX_Dust_Haze_WindGusts`** *(float/slider)* — **Gusts**: Strength of the periodic density pulses (behaviors 2 and 3 only). Range 0–1.

### Dust Mote
- **`EFX_Dust_Mote_SpatialHeader`** *(int/radio)* — *(inert section label "Dust Mote: Spatial Response")*: the settings below shape the motes' spatial response (how strongly the element follows the centralized Positioning Space control's World Space anchoring) and free-space motion.
- **`EFX_Dust_Mote_CameraResponse`** *(float/slider)* — **Camera Movement Response**: How strongly the motes' cell field follows the World Space (Motion-Anchored) positioning of the centralized Positioning Space control — only active while Position Space is World Space; 1.0 (the default) applies the full camera-motion compensation (world-anchored), 0 collapses to the view-space behavior (the swarm slides with the camera), intermediate values integrate the motion field at a proportionally reduced rate. The shared positioning component's far-field damping and sub-pixel ease-in apply on top; in View Space and Screen Space the response is inert. Range 0–1.
- **`EFX_Dust_Mote_Wander`** *(float/slider)* — **3D Wander**: Amplitude of the per-mote 3D wander — each mote drifts around its cell anchor in view space with a per-cell decorrelated phase (the lateral wander shifts the mote across its cell, the depth wander modulates its apparent size, reading as motes drifting toward and away from the camera); 0 pins every mote to its cell anchor. Range 0–1.
- **`EFX_Dust_Mote_WanderSpeed`** *(float/slider)* — **Wander Speed**: Rate of the per-mote 3D wander phases; 0 freezes the wander offsets. Range 0–2.
- **`EFX_Dust_Mote_StructureHeader`** *(int/radio)* — *(inert section label "Dust Mote: Structure")*: the settings below shape the mote particle body — its strength, count and per-mote silhouette.
- **`EFX_Dust_Mote_Strength`** *(float/slider)* — **Strength**: The mote element's master contribution gate — 0 bypasses the motes entirely (their march steps, density evaluations and transmittance collapse), 1.0 the full mote swarm. Range 0–1.
- **`EFX_Dust_Mote_Density`** *(float/slider)* — **Density**: The motes' base volume density multiplier — their Beer-Lambert extinction scales with it; combined with the Humidity floor of the Dust Mote: Color group. Range 0–2.
- **`EFX_Dust_Mote_MaxDistance`** *(float/slider)* — **Max Distance**: The mote march's maximum view-space reach; in the composite the larger of the two elements' distances sets the shared march length. Range 1–128, step 1.
- **`EFX_Dust_Mote_Size`** *(float/slider)* — **Size**: The mote hash-cell size in view-space units — smaller cells pack more, smaller motes, larger cells produce fewer, larger particles; the per-step depth fade (atmospheric perspective) shrinks far motes on top of this. Range 0.1–8, step 0.1.
- **`EFX_Dust_Mote_NearSize`** *(float/slider)* — **Near Depth Size**: The mote size multiplier at the march's near end — the near/far pair fixes how strongly motes shrink with depth (previously \1). 1.5 (the default) grows near motes to 1.5x their base Size; 1 disables near growth. Range 0.25–3, step 0.05.
- **`EFX_Dust_Mote_FarSize`** *(float/slider)* — **Far Depth Size**: The mote size multiplier at the march's far end — the depth fade interpolates from Near Depth Size down to this value. 0.5 (the default) halves far motes; equal to the near value disables the depth shrink. Range 0.25–3, step 0.05.
- **`EFX_Dust_Mote_Threshold`** *(float/slider)* — **Threshold**: The per-cell mote acceptance threshold — cells whose hash falls below it spawn a mote (lower values fill the volume with motes, higher values thin the swarm); modulated at runtime by the scene brightness (brighter areas lower it — more motes in the light). Range 0–1.
- **`EFX_Dust_Mote_RadiusMin`** *(float/slider)* — **Radius Min**: The minimum per-mote radius as a fraction of the cell — the base radius every mote's per-cell variation builds from. Range 0–0.5.
- **`EFX_Dust_Mote_RadiusVar`** *(float/slider)* — **Radius Variation**: The per-mote radius variation range added on top of the Radius Min through the per-cell hash — how much motes differ in size from their neighbors; 0 makes every mote the same size. Range 0–0.5.
- **`EFX_Dust_Mote_SpriteLifecycleHeader`** *(int/radio)* — *(inert section label "Dust Mote: Sprite & Lifecycle")*: the settings below cover the mote sprite rendering and the production lifecycle envelope.
- **`EFX_Dust_Mote_UseSpriteTexture`** *(bool)* — **Use Sprite Texture**: Renders each accepted mote through the suite's 4×4 dust sprite sheet (soft irregular particle silhouettes, selected by the cell hash) instead of the procedural radial falloff. Off by default.
- **`EFX_Dust_Mote_LifecycleEnable`** *(bool)* — **Enable Lifecycle**: The production mote spawn/hold/fade envelope — each mote cell carries a deterministic spawn time derived from its hash, and the mote's age within its lifetime drives a fade-in / hold / fade-out, decorrelated per cell so individual motes fade in and out independently; when off, every accepted mote holds at full opacity. On by default.
- **`EFX_Dust_Mote_Lifetime`** *(float/slider)* — **Lifetime**: The length of one mote lifecycle cycle in seconds (spawn, hold, fade, respawn), repeating indefinitely with a per-cell phase offset. Range 0.5–20, step 0.5.
- **`EFX_Dust_Mote_SpawnRate`** *(float/slider)* — **Spawn Rate**: The lifecycle duty cycle — at 1.0 each mote is alive for its full lifetime (respawning immediately), at 0.5 alive for half the lifetime then a gap, at 0 always fading out. Range 0–1.
- **`EFX_Dust_Mote_FadeDuration`** *(float/slider)* — **Fade Duration**: The fade-in and fade-out duration inside each lifecycle cycle (the hold time is the remainder). Range 0.05–3, step 0.05.

### Dust Mote: Lighting (radio header section inside the "Dust Mote" group)
- **`EFX_Dust_Mote_LightingHeader`** *(int/radio)* — *(inert section label "Dust Mote: Lighting")*: the settings below are the mote element's lighting response chain plus the mote-only glint pair and Light Emission (all routed through the shared `EFX_VCore_` lighting subsystem).
- **`EFX_Dust_Mote_Scattering`** *(float/slider)* — **Scattering Intensity**: The motes' in-scattered radiance intensity — how brightly the particles glow from scattered scene light; 0 leaves the motes dark (only extinction, no glow). Range 0–4.
- **`EFX_Dust_Mote_Extinction`** *(float/slider)* — **Extinction**: The motes' Beer-Lambert extinction coefficient — how strongly the mote body darkens the scene behind it; the mote density multiplies this coefficient inside its own transmittance (the motes never dim the haze's radiance). Range 0–2.
- **`EFX_Dust_Mote_BrightnessThreshold`** *(float/slider)* — **Brightness Threshold**: The scene luminance threshold that illuminates the motes — scene pixels brighter than this light the particles up (the brightness gate that concentrates motes around light shafts and lowers their acceptance threshold there). Range 0–2.
- **`EFX_Dust_Mote_LightResponse`** *(float/slider)* — **Luminance Response**: How strongly the motes respond to scene brightness — at 0 the motes are uniformly visible, at 1 significantly brighter near illuminated areas. Range 0–3.
- **`EFX_Dust_Mote_Anisotropy`** *(float/slider)* — **Anisotropy**: The Henyey-Greenstein phase function asymmetry of the motes' light response — positive forward-scattering, negative back-scattering, 0 isotropic; the Ray Tracing layer's phase-shaped implementations fold the average of both elements' asymmetries into their phase response. Range −0.85–0.85.
- **`EFX_Dust_Mote_GlintThreshold`** *(float/slider)* — **Glint Threshold**: The scene luminance above which a mote glints (sparkles); motes only — the haze element does not glint. Range 0–2.
- **`EFX_Dust_Mote_GlintStrength`** *(float/slider)* — **Glint Strength**: How brightly glinting motes sparkle above their base radiance (the glint bloom real dust exhibits in direct light); motes only. Range 0–4, step 0.05.
- **`EFX_Dust_Mote_LightEmission`** *(float/slider)* — **Light Emission**: Scales the mote element's radiance contribution independently of the element's Scattering Intensity (the motes carry their own emission control because they read as light-catching particles rather than a bulk medium); motes only. Range 0–4, step 0.05.

### Dust Mote: Color (radio header section inside the "Dust Mote" group)
- **`EFX_Dust_Mote_ColorHeader`** *(int/radio)* — *(inert section label "Dust Mote: Color")*: the settings below are the mote element's palette and color post-process chain (the same shared `EFX_VCore_` color chain both elements consume).
- **`EFX_Dust_Mote_ColorPreset`** *(int/combo)* — **Color Preset**: The motes' dust palette, resolved through the centralized EchelonFX preset table — Natural / Chroma / Source / Warm / Cold / Custom (Natural default: the motes' own tailored warm dust tone; Chroma couples to the pixel's own light-source chromaticity through the local `EFX_VCore_LocalChroma` estimate (no neighborhood fetch); Source applies the pixel's source scene color; Warm/Cold the shared suite-wide palette).
- **`EFX_Dust_Mote_CustomColor`** *(float3/color)* — **Color**: The motes' dust color (used when the Color Preset is Custom); the default matches the motes' Natural preset, so Custom starts exactly where Natural is.
- **`EFX_Dust_Mote_ColorAdaptation`** *(float/slider)* — **Color Adaptation**: The motes' chroma adaptation — progressively couples the resolved motes color toward the scene's dominant light-source chromaticity (the shared `EFX_VCore_DominantChroma` ring, fetched once per pixel while either element's adaptation is above 0), keeping the color's own luminance; works on top of any Color Preset. 0 (the default) keeps the resolved color. Range 0–1.
- **`EFX_Dust_Mote_Saturation`** *(float/slider)* — **Saturation**: Chroma of the resolved mote color — 0 the luma-only gray of the resolved palette, 1 the palette as-is, above 1 exaggerated chroma. Range 0–2.
- **`EFX_Dust_Mote_Humidity`** *(float/slider)* — **Humidity**: Adds a baseline density floor to the motes (a humid, heavy air read) — the floor joins the motes' base Density before the march. Range 0–1.
- **`EFX_Dust_Mote_Visibility`** *(float/slider)* — **Visibility**: Scales the motes' in-scattered radiance after the extinction (the air-clearness read: low visibility = bright dense particles, high visibility = faint dust). Range 0–4.
- **`EFX_Dust_Mote_ColorScattering`** *(float/slider)* — **Color Scattering**: Luminance-preserving scattering tint — drives the mote color's brightness with the local mote light (the pixel's own luminance) while keeping its chroma offsets, so bright sources genuinely tint the motes around them. Range 0–1.
- **`EFX_Dust_Mote_AmbientColorResponse`** *(float/slider)* — **Ambient Color Response**: Blends the mote color toward a bounded wide-radius ambient estimate of the environment (an 8-tap pixel-isotropic ring around the pixel) so the motes inherit the environment's chroma and illumination; 0 keeps the pure palette. Range 0–1.
- **`EFX_Dust_Mote_AtmosphericTint`** *(float/slider)* — **Atmospheric Tint**: The motes' aerial-perspective COLOR drift toward the shared aerial palette with depth, through the shared `EFX_VCore_AtmosphericTint` law; independent of the Atmospheric Perspective control (which shapes the per-step density and size fade). 0 (the default) keeps the resolved color. Range 0–1.

### Dust Mote: Animation (radio header section inside the "Dust Mote" group)
- **`EFX_Dust_Mote_AnimationHeader`** *(int/radio)* — *(inert section label "Dust Mote: Animation")*: the settings below are the mote element's atmospheric motion chain plus the mote-only floating drift pair (the dancing flake motion advecting the cell field).
- **`EFX_Dust_Mote_WindEnable`** *(bool)* — **Enable Dust Motion**: Master switch of the motes' atmospheric motion — the wind advects the motes' cell field through the volume (temporal + scene-depth anchored, so the motion does not shift with the camera) and modulates their density. On by default.
- **`EFX_Dust_Mote_WindBehavior`** *(int/combo)* — **Motion Behavior**: The mote motion's behavior layers — Drift (the baseline temporal + depth-anchored advection) / Drift + Turbulence (a domain warp of the motion field) / Drift + Gusts (periodic density pulses) / Drift + Turbulence + Gusts.
- **`EFX_Dust_Mote_WindSpeed`** *(float/slider)* — **Motion Speed**: Rate of the motes' drift and of their turbulence/gust phases. Range 0–2.
- **`EFX_Dust_Mote_WindStrength`** *(float/slider)* — **Motion Strength**: Amplitude of the motes' motion — the wind offset's reach and the density breathing the motion induces. Range 0–1.
- **`EFX_Dust_Mote_WindTurbulence`** *(float/slider)* — **Turbulence**: Strength of the turbulence domain warp (behaviors 1 and 3 only). Range 0–1.
- **`EFX_Dust_Mote_WindGusts`** *(float/slider)* — **Gusts**: Strength of the periodic density pulses (behaviors 2 and 3 only). Range 0–1.
- **`EFX_Dust_Mote_FloatSpeed`** *(float/slider)* — **Float Speed**: Rate of the mote-only floating drift (the dancing flake motion on top of the shared wind); motes only. Range 0–2.
- **`EFX_Dust_Mote_FloatStrength`** *(float/slider)* — **Float Strength**: Amplitude of the mote-only floating drift, advecting the motes' cell field through the volume — 0 leaves the motes on the wind alone; motes only. Range 0–1.

### Ray Tracing
The opt-in screen-space path-traced dust layer, ADDITIVE to the mote and haze systems (jittered depth-screened rays collect scene light and absorb it through the Beer-Lambert dust body; the estimator family lives in Core/EchelonFX_RayTracing.fxh — the shared `EFX_RT_VolumetricMarchRay` march core, the `EFX_RT_VolumetricPathTraceRay` bounded multiple-scattering path tracer and the `EFX_RT_HybridVolumetricRay` analytic merge serve the dust and the volumetric fog's path-traced layers).
- **`EFX_Dust_OverrideRT`** *(bool)* — **Override Ray Tracing**: When enabled, this effect runs its screen-space path-traced dust layer (selected below) regardless of the global Enable Ray Tracing toggle in the Framework — the override IS the enable (there is no separate local Enable Ray Tracing toggle); disabled by default (the layer runs when the framework's global master switch is on; with both off the effect renders its mote and haze systems alone). The shared Ray Length, Camera Field of View, Temporal Jitter and Jitter Pattern are inherited from the framework while the override is off.
- **`EFX_Dust_RTImplementation`** *(int/combo)* — **Implementation**: The screen-space path-tracing technique of the dust's path-traced light layer (additive to the mote and haze systems) — Screen-Space Path March (each jittered ray marches uniform strides toward its anchor, integrating Beer-Lambert transmittance and collecting depth-screened in-scattered scene light) / Exponential-Stride Path March (the shared exponential stride front-loads the near-origin strides where most of the dust's optical depth lives) / Long-Range Scatter Rays (a 2.5x reach with a quadratic, receiver-front-loaded stride distribution and a reduced ray count) / Volumetric Path Tracing (the genuine volumetric path tracer — a bounded multiple-scattering ladder on top of the primary march, Russian-roulette scattering events driven by the Scattering Albedo control below, each event sampling a Henyey-Greenstein secondary direction and tracing a short depth-screened secondary segment) / Hybrid Screen-Space + Volumetric (the screen-space march merged with the closed-form analytic single-scatter integral along the view ray, phase-shaped by the elements' average Anisotropy and weighted by the Hybrid Weight control).
- **`EFX_Dust_RTRayLength`** *(float/slider)* — **Ray Length**: Shared ray march reach multiplier — scales the rays' optical-depth integration reach and, with Long-Range Scatter Rays, the screen-space gather reach on top of the Gather Radius; inherited from the framework while the override is off. Range 0.25–4, step 0.05.
- **`EFX_Dust_RTCameraFOV`** *(float/slider)* — **Camera Field of View**: Shared approximate vertical FoV (aspect-corrected) used by the path-traced layer's view-space reconstruction; inherited from the framework while the override is off. Range 30–120, step 1.
- **`EFX_Dust_RTTemporalJitter`** *(bool)* — **Temporal Jitter**: Shared stochastic decorrelation toggle — off (the default) keeps the ray pattern frame-stable (a fixed dither, no shimmer), on decorrelates every frame with a golden-ratio phase so a temporal accumulator downstream averages out the noise; inherited from the framework while the override is off.
- **`EFX_Dust_RTJitterPattern`** *(int/combo)* — **Jitter Pattern**: Shared per-pixel phase source — Interleaved Gradient (the validated procedural hash, zero texture fetches) / Blue Noise (the framework's shared blue-noise dither tile); inherited from the framework while the override is off.
- **`EFX_Dust_RTAdvancedHeader`** *(int/radio)* — *(inert section label "Ray Tracing: Advanced")*: the settings below are the advanced parameters of the path-traced dust layer — the implementation-specific march tuning and the volumetric path tracer's scattering parameters (Scattering Albedo for the Volumetric Path Tracing implementation, Hybrid Weight for the Hybrid implementation). The shared ray parameters (Ray Length, Camera Field of View, Temporal Jitter, Jitter Pattern) sit directly under the Implementation selector above.
- **`EFX_Dust_RTGatherRadius`** *(float/slider)* — **Gather Radius**: Screen-space radius of the path rays' anchor disk around each pixel, in pixels — larger radii collect light from farther scene regions into the dust volume at the same ray budget, smaller radii concentrate the collection locally. Range 4–64, step 1.
- **`EFX_Dust_RTStepLength`** *(float/slider)* — **March Step Length**: Scales each march step's share of the ray's optical depth (the Beer-Lambert integration granularity) — 1.0 keeps the reference integration. Range 0.25–4, step 0.05.
- **`EFX_Dust_RTOcclusionBias`** *(float/slider)* — **Occlusion Shell Thickness**: Depth-shell thickness of the path rays' occlusion test, in normalized linearized depth — 0 collapses the shell to the epsilon floor (the hardest test). Range 0–0.1, step 0.002.
- **`EFX_Dust_RTScatteringAlbedo`** *(float/slider)* — **Scattering Albedo**: Single-scattering albedo of the Volumetric Path Tracing implementation — the per-step probability that a ray scatters (a Henyey-Greenstein secondary direction is sampled and a short depth-screened secondary segment traced) instead of passing straight through; 0 disables the scattering ladder entirely (the estimator collapses to the plain screen-space march), higher values scatter more light through the dust body. Applies only while Volumetric Path Tracing is selected. Range 0–1, step 0.05, default 0.5.
- **`EFX_Dust_RTHybridWeight`** *(float/slider)* — **Hybrid Weight**: Merge weight of the Hybrid Screen-Space + Volumetric implementation — how much of the layer's radiance comes from the analytic single-scatter integral (phase-shaped by the elements' average Anisotropy, evidence-dimmed by the march's own occlusion) versus the screen-space march evidence; 0 keeps the pure screen-space march, 1.0 adds the full analytic contribution on top. Applies only while Hybrid Screen-Space + Volumetric is selected. Range 0–1, step 0.05, default 0.5.

### Adaptive Sampling
- **`EFX_Dust_OverrideAS`** *(bool)* — **Override Adaptive Sampling**: When enabled, this effect uses its own Sampling Policy selection below instead of the framework's global setting; disabled by default (the effect follows the framework's global Enable Adaptive Sampling master switch — Fixed Quality while that switch is off). The policy scales the Ray Tracing path-march budget (the ray and step counts of every path-traced implementation).
- **`EFX_Dust_SamplingPolicy`** *(int/combo)* — **Sampling Policy**: Local sample-budget policy for the Ray Tracing path-march while Override Adaptive Sampling is enabled — Fixed Quality (the quality ladder only) / Depth/Edge Adaptive (weights the budget by local depth/edge complexity) / Frame-Time Guard (ReShade's last-frame time scales the budget) / Hybrid Adaptive (combines both).
- **`EFX_Dust_TargetFrameTimeMs`** *(float/slider)* — **Target Frame Time (Ms)**: Frame budget (milliseconds) at which the frame-time guard starts reducing the Ray Tracing path-march budgets; requires a non-fixed sampling policy. Range 8–50, step 0.5, default 16.7.
- **`EFX_Dust_MinimumBudgetRatio`** *(float/slider)* — **Minimum Sample Budget Ratio**: Lower bound on the Ray Tracing path-march sample budget under frame-time pressure, as a ratio of the requested count. Range 0.25–1, step 0.05.

### Blending
- **`EFX_Dust_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, uses its own Blend Mode and Opacity instead of the framework globals. The Opacity applies as-is (the dust layer already carries its own extinction fade); under the artistic blend modes the composite is restricted to the areas where dust is active through the presence-scoped region, so dust-free pixels are returned exactly untouched. Blending is implicitly active for this effect regardless of the framework's Blending settings.
- **`EFX_Dust_Blend`** *(int/combo)* — **Blend Mode**: Composite method for the dust layer (the shared 23-mode Normal–Hard Mix set).
- **`EFX_Dust_Opacity`** *(float/slider)* — **Opacity**: Final mix between the game image and the composited dust result. Range 0–1.

### Film Grain
- **`EFX_Dust_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_Dust_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_Dust_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_Dust_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_Dust_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_Dust_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_Dust_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_Dust_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_Dust_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, uses its own Depth Buffer settings instead of the framework globals (the depth range gates the composite region in every blend mode; under the artistic modes the region is additionally scoped to the dust presence). Depth is implicitly active for this effect regardless of the framework's Depth Detection toggle.
- **`EFX_Dust_DepthLayer`** *(int/combo)* — **Depth Range**: Limits where the dust renders, in ReShade normalized linearized depth. Items: Full Screen / Foreground / Midground / Background / Midground + Background / Custom Range.
- **`EFX_Dust_DepthNear`** *(float/slider)* — **Near Depth Layer**: Near culling point for the Custom Range preset (0 = near plane). Range 0–1.
- **`EFX_Dust_DepthFar`** *(float/slider)* — **Far Depth Layer**: Far culling point for the Custom Range preset (1 = far plane / sky). Range 0–1.
- **`EFX_Dust_DepthCull`** *(float/slider)* — **Culling Softness**: Width of the smooth transition at both culling points; 0 = hard step. Range 0–0.25.

### Debanding & Dithering
- **`EFX_Dust_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses its own Debanding & Dithering settings, restricted to the areas where volumetric dust is active (the dust presence factor); DD is implicitly active for this effect (the local modes apply even if the framework's modes are Off).
- **`EFX_Dust_DebandMode`** *(int/combo)* — **Debanding System**: Per-effect counterpart of the framework's debanding selector. Items: Off / Standard / Advanced.
- **`EFX_Dust_DebandStrength`** *(float/slider)* — **Debanding Strength**: Per-effect counterpart of the framework's debanding strength slider. Range 0–1.
- **`EFX_Dust_DebandThreshold`** *(float/slider)* — **Banding Detection Threshold**: In LSB units of the resolved output bit depth. Range 0–4.
- **`EFX_Dust_DebandSampling`** *(int/combo)* — **Sampling Quality**: Per-effect debanding neighborhood footprint. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_Dust_DitherMode`** *(int/combo)* — **Dithering System**: Per-effect counterpart of the framework's dithering selector. Items: Off / Ordered / Blue Noise.
- **`EFX_Dust_DitherStrength`** *(float/slider)* — **Dithering Strength**: 1.0 is the classic full-scale dither (±0.5 LSB of the resolved output bit depth). Range 0–1.
- **`EFX_Dust_OutputBitDepth`** *(int/combo)* — **Output Bit Depth**: Per-effect output precision. Items: Auto / 6-bit / 8-bit / 10-bit / 16-bit.

### Debug
- **`EFX_Dust_Debug`** *(int/combo)* — **Debug View**: Diagnostic views (15 entries); 0–5 shared contract (views 3–4 fold in the blending, chromatic-aberration and depth-range contributions), 6 Dust Opacity (the combined dust amount mask, 1 − hazeTransmittance × moteTransmittance), 7 Scattering Radiance (the combined in-scattered radiance from both systems at full intensity), 8 Density Field (the volumetric density noise sampled at the current cell, max of both systems), 9 Haze Subsystem (the haze element's own opacity + radiance in isolation), 10 Mote Subsystem (the mote element's own opacity + radiance in isolation), 11 Path-Traced Light (the Ray Tracing layer's path-traced in-scattered light with its occlusion dimming; black while the layer is disabled), 12–14 shared Debanding & Dithering diagnostics.

---

## EchelonFX_Bloom

*EchelonFX bloom (optical glow and highlight bloom effects).*

**Implementation selector** — `EFX_Bloom_Implementation` — *Implementation*:
0. Multi-Scale Bloom — progressive separable diffusion over two pooled scales plus a sparse third-scale reconstruction pass (half resolution), mixed by the Gaussian bloom curve.
1. Dual-Filter Bloom — Kawase-style offset down/up pyramid: two down levels and two up levels recombine into a soft, very cheap wide glow through the energy-normalized fold.
2. Orton Glow — threshold-free photographic Orton effect: luminance-modulated variable-radius blur, wide/tight mix through the bloom curve center, double screen blend and a max() pure-brightening preserve.
3. HDR Highlight Bloom — the multi-scale chain with a tighter curve bias and a forward ACES-Fit tonemap on the bloom layer (white point = the highlight expansion ceiling), so large highlights roll off physically instead of clipping additively.

The former None bypass and Depth-Focused Bloom implementations were removed: Strength 0 fast-paths the composite and the in-chain depth gate was retired with the depth-mask machinery.

### Bloom
- **`EFX_Bloom_Implementation`** *(int)* — **Implementation**: Active bloom implementation (the four above; every one fully consumes the shared settings below). Setting the master Strength to 0 bypasses the whole chain (the composite fast-paths to the source).
- **`EFX_Bloom_Quality`** *(int)* — **Quality**: Sampling fidelity of every stage: separable blur taps per side (2/3/5/7), shared radius scale (0.75×/1.0×/1.25×/1.5×), third-scale rings grow per tier; Global follows framework.
- **`EFX_Bloom_Strength`** *(float)* — **Strength**: Master mix of the whole effect: 0 leaves the image untouched, 1 applies the full bloom contribution.
- **`EFX_Bloom_Intensity`** *(float)* — **Intensity**: Gain of the bloom glow layer before the Strength mix.
- **`EFX_Bloom_SceneIntensity`** *(float)* — **Scene-Adaptive Intensity**: Scene-adaptive bloom intensity: scales the bloom contribution by the local source luminance so brighter areas receive proportionally more bloom.
- **`EFX_Bloom_SceneSaturation`** *(float)* — **Scene-Adaptive Saturation**: Scene-luma-driven bloom desaturation: desaturates the bloom toward its own luminance in bright scenes, keeps it saturated in dark scenes.
- **`EFX_Bloom_Threshold`** *(float)* — **Highlight Threshold**: Luminance where the bloom knee begins, in the inverse-tonemapped expanded range.
- **`EFX_Bloom_Knee`** *(float)* — **Highlight Knee**: Width of the quadratic soft knee below the Highlight threshold, as a fraction of the threshold.
- **`EFX_Bloom_MaxBrightness`** *(float)* — **Highlight Expansion Ceiling**: Headroom multiplier of the inverse-Reinhard expansion; higher values push brighter highlights into the bloom chain.
- **`EFX_Bloom_Radius`** *(float)* — **Radius**: Scales the half-resolution blur distance of the bloom chain; wide scale runs at 2.4× this radius, sparse third scale beyond it.
- **`EFX_Bloom_BlurIntensity`** *(float)* — **Blur Intensity**: Magnitude of the blur the active implementation applies to its extracted highlights — how strongly the kernels blur, independent of the spatial Radius.
- **`EFX_Bloom_CurveSpread`** *(float/slider)* — **Bloom Curve Spread**: Width of the Gaussian weighting across the multi-scale chain's three scales (base, 2.4x wide band, sparse third band) — lower concentrates the mix on the wide band (a smoother, haze-like glow), higher blends more of the crisp base and sparse third scale in (a broader, more structured glow). The former retired CurveSpread uniform, restored: default 0.45 weights the wide band at about 86 percent. Range 0.15–1, step 0.01. Inert for Dual-Filter Bloom and Orton Glow (no three-scale mix).
- **`EFX_Bloom_HighlightSaturation`** *(float)* — **Highlight Saturation**: Saturation of the extracted highlight layer: 0 monochrome glow, 1 keeps colors, 2 doubles chroma.
- **`EFX_Bloom_HighlightTint`** *(float3)* — **Highlight Tint**: Color multiplier on the extracted highlight layer. Neutral white by default.
- **`EFX_Bloom_EdgeProtection`** *(float)* — **Edge Protection**: Edge-aware tap rejection: taps weighted down when their color differs from the center (highlight glow stops bleeding across bright/dark edges).

### Blending
- **`EFX_Bloom_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, uses its own Blend mode/Opacity instead of framework globals; disabled by default.
- **`EFX_Bloom_Blend`** *(int)* — **Blend Mode**: Composite method for the bloom layer (Normal through Hard Mix separable + W3C non-separable modes).
- **`EFX_Bloom_Opacity`** *(float)* — **Opacity**: Final mix between the game image and the composited bloom result.

### Film Grain

- **`EFX_Bloom_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_Bloom_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_Bloom_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_Bloom_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_Bloom_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_Bloom_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_Bloom_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_Bloom_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_Bloom_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, uses its own Depth Buffer values instead of framework globals; disabled by default.
- **`EFX_Bloom_DepthLayer`** *(int)* — **Depth Range**: Limits where the effect renders, in normalized linearized depth (Full Screen / Foreground / Midground / Background / Midground + Background / Custom Range).
- **`EFX_Bloom_DepthNear`** *(float)* — **Near Depth Layer**: Near culling point for the Custom Range preset, in normalized linearized depth (0 = near plane).
- **`EFX_Bloom_DepthFar`** *(float)* — **Far Depth Layer**: Far culling point for the Custom Range preset, in normalized linearized depth (1 = far plane / sky).
- **`EFX_Bloom_DepthCull`** *(float)* — **Culling Softness**: Width of the smooth transition at both culling points; 0 produces a hard step.

### Debanding & Dithering
- **`EFX_Bloom_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses its own Debanding & Dithering values instead of framework globals; disabled by default.
- **`EFX_Bloom_DebandMode`** *(int)* — **Debanding System**: Per-effect debanding selector (Off / Standard / Advanced); only applies while Override is enabled.
- **`EFX_Bloom_DebandStrength`** *(float)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull this effect's output toward the local average.
- **`EFX_Bloom_DebandThreshold`** *(float)* — **Banding Detection Threshold**: Banding detection threshold in LSB units of the resolved output bit depth.
- **`EFX_Bloom_DebandSampling`** *(int)* — **Sampling Quality**: Per-effect sampling quality (Performance/Balanced 4 taps, Quality/Ultra 8 taps, Global follows framework).
- **`EFX_Bloom_DitherMode`** *(int)* — **Dithering System**: Per-effect dithering selector (Off / Ordered 8×8 Bayer / Blue Noise). Ordered is spatially stable; Blue Noise is frame-cycled, bounded to half an LSB.
- **`EFX_Bloom_DitherStrength`** *(float)* — **Dithering Strength**: 1.0 is the classic full-scale dither (±0.5 LSB of the resolved output bit depth).
- **`EFX_Bloom_OutputBitDepth`** *(int)* — **Output Bit Depth**: Per-effect output bit depth (Auto / 6-bit / 8-bit / 10-bit / 16-bit).

### Debug
- **`EFX_Bloom_Debug`** *(int)* — **Debug View**: Diagnostic views; 0–5 shared EchelonFX debug contract, 6 Extracted Highlights, 7 Wide Bloom Scale, 8 Implementation Identifier, 9–11 Debanding & Dithering diagnostics.

---

## EchelonFX_Diffusion

*EchelonFX diffusion (wide optical diffusion and film halation).*

**Implementation selector** — `EFX_Diffusion_Implementation` — *Implementation*:
0. Pro-Mist / Soft FX — a bidirectional gather with a highlight-keyed soft bloom: the scene's luminance mass is gathered wide and re-keyed through the Diffusion Threshold/Knee window so highlights bloom while shadow detail is preserved (the Tiffen Soft-FX / Schneider Digicon family).
1. Black Pro-Mist — gentle halation with controlled flare around highlights while darker shadows are preserved: a contrast-reducing photographic blend that lifts midtones and slightly flattens contrast without washing the blacks.
2. Vintage Film Halation — the silver-halide emulsion's spectral red-channel backscatter: bright highlights create a warm red glow that spreads through the film base; the wide gather is tinted and the Threshold/Knee window shapes the highlight-keyed spectral backscatter.
3. Optical Printing Glow — the analog optical printer's lens bloom: a multi-stop soft glow that builds from repeated optical passes; a cascaded multi-radius gather blends the soft-wash and tight-core scales.

The retired None entry and the removed kernels (Falloff Wide Gather, Orton Soft Focus, Photographic Luma-Key, Anamorphic Stretch, Mitchell-Netravali) were removed; the master-contribution fast path covers the bypass and the four film-emulsion models own the selector.

### Diffusion
- **`EFX_Diffusion_Implementation`** *(int)* — **Implementation**: Active diffusion implementation; None bypasses the whole stage at zero cost; stage is independent of the Bloom effect's implementation and highlight controls.
- **`EFX_Diffusion_Quality`** *(int)* — **Quality**: Sampling fidelity of the gathers: diffusion/halation rings (4/8/12/16 taps) grow per tier; spacing scales 0.75×/1.0×/1.25×/1.5×; Global follows framework.
- **`EFX_Diffusion_Strength`** *(float)* — **Strength**: Master mix of the whole effect: 0 leaves the image untouched, 1 applies the full diffusion and halation contribution.
- **`EFX_Diffusion_Intensity`** *(float)* — **Intensity**: Gain of the combined diffusion and halation glow layer before the Strength mix.
- **`EFX_Diffusion_Amount`** *(float)* — **Diffusion Amount**: Amount of the wide diffusion glow gathered from the stage's own scene-light source; 0 disables the wide gather entirely.
- **`EFX_Diffusion_Threshold`** *(float)* — **Diffusion Threshold**: Luminance where the diffusion stage's own scene-light extraction begins (knee anchor of the independent source bright pass). Independent of Bloom's Highlight threshold.
- **`EFX_Diffusion_Knee`** *(float)* — **Diffusion Knee**: Width of the quadratic soft knee below the Diffusion threshold, as a fraction of the threshold.
- **`EFX_Diffusion_ShadowVeil`** *(float/slider)* — **Shadow Veil**: Balance between the keyed highlight bloom and the shadow wash of every implementation's keyed blend — the (1 − key) residual term that returns part of the gathered veil's shadow detail (the Soft-FX contract; previously the fixed 0.5 gain on all three implementations). Lower tightens the effect onto the keyed highlights; higher lifts more of the veil into the shadows (a milkier wash). Range 0–1, step 0.05, default 0.5.
- **`EFX_Diffusion_Scale`** *(float)* — **Diffusion Scale**: Position of the diffusion in the scale hierarchy, in multiples of the stage's own tight-scale spacing (1 = tight scale, 8 = enormous soft wash).
- **`EFX_Diffusion_Radius`** *(float)* — **Diffusion Radius**: Fine trim on the diffusion gather radius on top of the Diffusion scale.
- **`EFX_Diffusion_Falloff`** *(float)* — **Diffusion Falloff**: Shape of the diffusion kernel falloff: below 1 fattens tails into long scatter, above 1 tightens glow toward center.
- **`EFX_Diffusion_Desaturation`** *(float)* — **Diffusion Desaturation**: How far the wide diffusion layer is pulled toward monochrome. Neutral under Photographic Luma-Key.
- **`EFX_Diffusion_EdgeProtection`** *(float)* — **Edge Protection**: Edge-aware tap rejection in the diffusion/halation gathers: taps weighted down when their color differs from the center.
- **`EFX_Diffusion_HalationStrength`** *(float)* — **Halation Strength**: Amount of the film-halation glow: a threshold-independent, tinted low-frequency scatter around bright areas (physically the red-channel scatter of film stock).
- **`EFX_Diffusion_HalationRadius`** *(float)* — **Halation Radius**: Radius of the halation gather in multiples of the diffusion stage's own tight-scale spacing; with Spectral Halation > 0 this is the red channel's radius.
- **`EFX_Diffusion_HalationSpectral`** *(float)* — **Spectral Halation**: Wavelength-scaled scatter width of the halation (longer wavelengths backscatter wider); 0 keeps single-radius gather, higher values run three channel-separated gathers at wavelength-scaled radii.
- **`EFX_Diffusion_HalationTint`** *(float3)* — **Halation Tint**: Color of the halation scatter (Vintage Film Halation), normalized to its brightest channel so white is the neutral untinted backscatter; warm red-orange default reproduces film-stock red-halation heritage.

### Blending
- **`EFX_Diffusion_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, uses its own Blend mode/Opacity instead of framework globals; disabled by default.
- **`EFX_Diffusion_Blend`** *(int)* — **Blend Mode**: Composite method for the diffusion layer (Normal through Hard Mix separable + W3C non-separable modes).
- **`EFX_Diffusion_Opacity`** *(float)* — **Opacity**: Final mix between the game image and the composited diffusion result.

### Film Grain

- **`EFX_Diffusion_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_Diffusion_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_Diffusion_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_Diffusion_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_Diffusion_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_Diffusion_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_Diffusion_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_Diffusion_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_Diffusion_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, uses its own Depth Buffer values instead of framework globals; disabled by default.
- **`EFX_Diffusion_DepthLayer`** *(int)* — **Depth Range**: Limits where the effect renders, in normalized linearized depth (Full Screen / Foreground / Midground / Background / Midground + Background / Custom Range).
- **`EFX_Diffusion_DepthNear`** *(float)* — **Near Depth Layer**: Near culling point for the Custom Range preset, in normalized linearized depth (0 = near plane).
- **`EFX_Diffusion_DepthFar`** *(float)* — **Far Depth Layer**: Far culling point for the Custom Range preset, in normalized linearized depth (1 = far plane / sky).
- **`EFX_Diffusion_DepthCull`** *(float)* — **Culling Softness**: Width of the smooth transition at both culling points; 0 produces a hard step.

### Debanding & Dithering
- **`EFX_Diffusion_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses its own Debanding & Dithering values instead of framework globals; disabled by default.
- **`EFX_Diffusion_DebandMode`** *(int)* — **Debanding System**: Per-effect debanding selector (Off / Standard / Advanced); only applies while Override is enabled.
- **`EFX_Diffusion_DebandStrength`** *(float)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull this effect's output toward the local average.
- **`EFX_Diffusion_DebandThreshold`** *(float)* — **Banding Detection Threshold**: Banding detection threshold in LSB units of the resolved output bit depth.
- **`EFX_Diffusion_DebandSampling`** *(int)* — **Sampling Quality**: Per-effect sampling quality (Performance/Balanced 4 taps, Quality/Ultra 8 taps, Global follows framework).
- **`EFX_Diffusion_DitherMode`** *(int)* — **Dithering System**: Per-effect dithering selector (Off / Ordered 8×8 Bayer / Blue Noise). Ordered is spatially stable; Blue Noise is frame-cycled, bounded to half an LSB.
- **`EFX_Diffusion_DitherStrength`** *(float)* — **Dithering Strength**: 1.0 is the classic full-scale dither (±0.5 LSB of the resolved output bit depth).
- **`EFX_Diffusion_OutputBitDepth`** *(int)* — **Output Bit Depth**: Per-effect output bit depth (Auto / 6-bit / 8-bit / 10-bit / 16-bit).

### Debug
- **`EFX_Diffusion_Debug`** *(int)* — **Debug View**: Diagnostic views; 0–5 shared EchelonFX debug contract, 6 Diffusion Buffer (raw gather ×4), 7 Halation Contribution (raw tinted halation ×4), 8 Implementation Identifier, 9–11 Debanding & Dithering diagnostics.

---

## EchelonFX_HDR

*EchelonFX HDR (HDR-style dynamic-range reconstruction).*

**Implementation selector** — `EFX_HDR_Implementation` — *Implementation*:
0. None — bypasses the HDR implementation stage entirely.
1. Guided Range Recovery — reconstructs dynamic range from an edge-aware guided base/detail split with SRS-style highlight reflectance recovery and shadow-weighted virtual-exposure lifting.
2. Highlight Expansion — inverse-tonemaps clipped highlights into real headroom for a downstream tone operator to map back (pair it with the Color Tone effect's Tone-Mapping operator; without one expanded values clip at white).
3. Adaptive Normalization — measures per-channel scene bounds over time and stretches the image toward the full display range with highlight/shadow respect mixes.

### HDR
- **`EFX_HDR_Implementation`** *(int)* — **Implementation**: Active HDR implementation; None bypasses the stage entirely; no implementation applies a hidden tone curve, grading, exposure or LUT.
- **`EFX_HDR_Quality`** *(int)* — **Quality**: Sampling fidelity of quality-scalable stages: metering grid (8/10/12/14 samples per side), guided-recovery ring ladder (2/3/4/5 rings), expansion peak-protection ladder (0/4/8/12 taps), normalization cell taps (1/4/9/16); Global follows framework.
- **`EFX_HDR_Strength`** *(float)* — **Strength**: Master mix of the active HDR implementation's reconstructed result against the exposure-expanded input; 0 neutral (identical to None), 1 full reconstruction.
- **`EFX_HDR_Intensity`** *(float)* — **Intensity**: Drive of the reconstruction itself: guided log-detail gain (Guided), expansion push above neighborhood headroom (Expansion), measured-stretch correction mix (Adaptive).
- **`EFX_HDR_DynamicRange`** *(float)* — **Dynamic Range**: Headroom multiplier of the reconstruction (8 = 8× luminance, ~3 stops); ceiling of guided ratio clamp and highlight-expansion white and shadow-lift span. Neutral for Adaptive Normalization's rendering.
- **`EFX_HDR_LocalAdaptation`** *(float)* — **Local Adaptation**: Spatial scale of the local analysis: guided base gather radius (Guided Range Recovery); 0 collapses analysis onto the pixel. Neutral for Highlight Expansion and Adaptive Normalization.
- **`EFX_HDR_HighlightRecovery`** *(float)* — **Highlight Recovery**: How strongly near-white content is reconstructed: SRS reflectance gain (Guided), expansion above midtones (Expansion), white-respect mix (Adaptive).
- **`EFX_HDR_ShadowRecovery`** *(float)* — **Shadow Recovery**: How strongly deep shadows are reconstructed: shadow-weighted virtual-exposure lift (Guided), pre-expansion shadow lift (Expansion), black-point respect mix (Adaptive).
- **`EFX_HDR_ShadowCeiling`** *(float/slider)* — **Shadow Recovery Ceiling**: The luminance ceiling where Shadow Recovery stops lifting — every shadow-weighted mask fades out above this luma (previously \1). Lower confines the recovery to the deepest shadows; higher extends it into the midtones. Range 0.10–0.60, step 0.01, default 0.30. Neutral for Adaptive Normalization's black-point respect mix.
- **`EFX_HDR_DetailPreservation`** *(float)* — **Detail Preservation**: Protection of existing detail against the reconstruction: guided edge-awareness epsilon (Guided), local-peak cap (Expansion), measured-bounds softening (Adaptive).
- **`EFX_HDR_MidtoneCorrection`** *(float)* — **Midtone Correction**: Measured-midtone cast removal for Adaptive Normalization (the documented measured-midtone cast-removal model): scales how strongly the scene's measured midpoint cast is subtracted, luma re-added so it de-tints without dimming. Neutral for other implementations.
- **`EFX_HDR_Defog`** *(float)* — **Defog**: Fog/haze cast removal: subtracts a user-specified fog color from the source before HDR processing, removing the color cast foggy scenes impose on the whole frame.
- **`EFX_HDR_FogColor`** *(float3)* — **Fog Color**: The fog/haze cast color to subtract (used by the Defog slider above); match to the scene's dominant fog tint.

### Exposure
- **`EFX_HDR_UseExposure`** *(bool)* — **Use Exposure**: Master switch of the whole Exposure stage; unchecked (default) circumvents all exposure calculations wherever technically feasible.
- *(removed)* **`EFX_HDR_UseMotionReprojection`** — the hidden "Motion-Reprojected History" toggle was removed (dead control): the normalization histories are 1x1, so every reprojected UV hit the same texel and the toggle provably could not change the output - it only paid a motion fetch plus a re-sample per statistics pass while enabled. The histories keep storing at the same UV (the former default, bit-identical).
- **`EFX_HDR_UseAutoExposure`** *(bool)* — **Use Auto Exposure**: Single control point for auto exposure (requires Use exposure): keeps a persistent 1×1 history and uses the adapted scene exposure on top of the manual stops.
- **`EFX_HDR_MeteringWeight`** *(float)* — **Center-Weighted Metering**: Blends full-frame metering grid toward center-weighted photographic meter; 0 is default full-frame mean (bit-identical), 1 is full center bias.
- **`EFX_HDR_MeteringCenter`** *(float2)* — **Metering Center**: Focal point of the center-weighted metering falloff, in screen UV (0.5/0.5 = screen center).
- **`EFX_HDR_Exposure`** *(float)* — **Exposure (Stops)**: Manual exposure offset in stops, added on top of the auto-exposure result when Use auto exposure is checked and its state is fresh.
- **`EFX_HDR_ExposureCompensation`** *(float)* — **Exposure Compensation**: Offset added to the adapted auto-exposure result before the Minimum/Maximum clamps (camera-style exposure compensation).
- **`EFX_HDR_ExposureSpeedUp`** *(float)* — **Adaptation Speed Up**: Temporal adaptation rate when the measured scene grows brighter; shared by auto exposure and Adaptive Normalization bounds.
- **`EFX_HDR_ExposureSpeedDown`** *(float)* — **Adaptation Speed Down**: Temporal adaptation rate when the measured scene grows darker; usually set lower than up speed to avoid pumping.
- **`EFX_HDR_FreezeAdaptation`** *(bool)* — **Freeze Adaptation**: Freezes temporal adaptation of both auto exposure and Adaptive Normalization at their current state while checked; F10 reset key still reseeds.
- **`EFX_HDR_MinExposure`** *(float)* — **Minimum Exposure**: Lower clamp (stops) on the adapted exposure plus compensation; protects against night scenes driving the image to black.
- **`EFX_HDR_MaxExposure`** *(float)* — **Maximum Exposure**: Upper clamp (stops) on the adapted exposure plus compensation; protects against dark scenes blowing the image out.

### Blending
- **`EFX_HDR_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, uses its own Blend mode/Opacity instead of framework globals; disabled by default.
- **`EFX_HDR_Blend`** *(int)* — **Blend Mode**: Composite method for the HDR-reconstructed result (Normal through Hard Mix separable + W3C non-separable modes).
- **`EFX_HDR_Opacity`** *(float)* — **Opacity**: Final mix between the game image and the processed result.

### Film Grain

- **`EFX_HDR_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_HDR_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_HDR_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_HDR_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_HDR_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_HDR_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_HDR_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_HDR_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_HDR_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, uses its own Depth Buffer values instead of framework globals; disabled by default.
- **`EFX_HDR_DepthLayer`** *(int)* — **Depth Range**: Limits where the processed result contributes, in normalized linearized depth; mask controls only the final contribution (global color transforms).
- **`EFX_HDR_DepthNear`** *(float)* — **Near Depth Layer**: Near culling point for the Custom Range preset, in normalized linearized depth (0 = near plane).
- **`EFX_HDR_DepthFar`** *(float)* — **Far Depth Layer**: Far culling point for the Custom Range preset, in normalized linearized depth (1 = far plane / sky).
- **`EFX_HDR_DepthCull`** *(float)* — **Culling Softness**: Width of the smooth transition at both culling points; 0 produces a hard step.

### Debanding & Dithering
- **`EFX_HDR_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses its own Debanding & Dithering values instead of framework globals; disabled by default.
- **`EFX_HDR_DebandMode`** *(int)* — **Debanding System**: Per-effect debanding selector (Off / Standard / Advanced); only applies while Override is enabled.
- **`EFX_HDR_DebandStrength`** *(float)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull this effect's output toward the local average.
- **`EFX_HDR_DebandThreshold`** *(float)* — **Banding Detection Threshold**: Banding detection threshold in LSB units of the resolved output bit depth.
- **`EFX_HDR_DebandSampling`** *(int)* — **Sampling Quality**: Per-effect sampling quality (Performance/Balanced 4 taps, Quality/Ultra 8 taps, Global follows framework).
- **`EFX_HDR_DitherMode`** *(int)* — **Dithering System**: Per-effect dithering selector (Off / Ordered 8×8 Bayer / Blue Noise). Ordered is spatially stable; Blue Noise is frame-cycled, bounded to half an LSB.
- **`EFX_HDR_DitherStrength`** *(float)* — **Dithering Strength**: 1.0 is the classic full-scale dither (±0.5 LSB of the resolved output bit depth).
- **`EFX_HDR_OutputBitDepth`** *(int)* — **Output Bit Depth**: Per-effect output bit depth (Auto / 6-bit / 8-bit / 10-bit / 16-bit).

### Debug
- **`EFX_HDR_Debug`** *(int)* — **Debug View**: Diagnostic views; 0–5 shared EchelonFX debug contract, 6 Implementation Identifier, 7 Auto-Exposure State, 8 Exposure & HDR Reconstruction, 9 HDR Recovery & Push, 10–12 Debanding & Dithering diagnostics.

---

## EchelonFX_ColorTone

*EchelonFX color tone (tone mapping, color grading and LUT display transform).*

**Implementation selector** — `EFX_ColorTone_Implementation` — *Implementation*:
0. None — bypasses the whole effect: the frame passes through untouched (pure passthrough composite).
1. Custom Pipeline — runs every stage below through its own controls — tone mapping (operator + strength), color grading (master toggle + transforms + gamut mapping) and the 3D LUT stage.
2. LUT-Only — runs the LUT stage alone; the tone-mapping and grading stages are bypassed regardless of their settings, so a creative cube can grade the frame without any curve reshaping.

### Color Tone
- **`EFX_ColorTone_Implementation`** *(int)* — **Implementation**: Active display-transform pipeline; None bypasses the whole effect (passthrough), the named pipelines pin the tone operator to their recipe.
- **`EFX_ColorTone_Quality`** *(int)* — **Quality**: Sampling fidelity of the LUT dispatch: the quality ladder samples 17-point at Performance and 17/33/65 trilinear from Balanced up (built-ins ship 17/33/65); Global follows framework. Analytic operators/grading have no quality-dependent path.

### LUTs
- **`EFX_ColorTone_LUTProfile`** *(int)* — **LUT Selection**: 3D LUT applied after grading (ui_items built dynamically by the catalog tool as `EFX_CATALOG_LUT_ITEMS`); None (initial) bypasses the whole stage. Quality tiers detected per profile (built-ins ship 17/33/65).
- **`EFX_ColorTone_LUTStrength`** *(float)* — **LUT Strength**: Mix of the selected LUT into the graded image.
- **`EFX_ColorTone_LUTDomain`** *(int)* — **LUT Domain Handling**: How input outside the catalog domain is treated (Clamp to domain / Fade outside domain / Extrapolate beyond domain).
- **`EFX_ColorTone_LUTInterpolation`** *(int)* — **LUT Interpolation Quality**: Interpolation of the cube lookup (Match quality tier / Force linear (trilinear) / Force point (nearest) / Tetrahedral (sharpened)).

### Tone Mapping
- **`EFX_ColorTone_TMOperator`** *(int)* — **Implementation**: Tone-mapping operator (None / Filmic Shoulder / Reinhard / Extended Reinhard / ACES-Fit Approximation / Parametric Filmic / AgX (Base) / Piecewise Filmic); None bypasses the stage at zero cost (the label was renamed to match the suite's Implementation-selector convention).
- **`EFX_ColorTone_TMStrength`** *(float)* — **Tone-Mapping Strength**: Mix between the stage input and the operator output; 0 bypasses the tone-mapping stage entirely.
- **`EFX_ColorTone_WhitePoint`** *(float)* — **White Point**: Input anchor of the tone-curve highlight roll-off, consumed by EVERY operator: the white-normalized operators (Filmic Shoulder, Parametric Filmic, Extended Reinhard) map exactly this input to white (all three curves normalize at the anchor), while the four fixed reference transforms (Reinhard, ACES-Fit Approximation, AgX (Base), Piecewise Filmic) take it as an input-range re-key of the linear signal — 4.0 is their calibrated neutral (bit-identical), lower values pull the shoulder engagement earlier, higher values extend the linear reach.
- **`EFX_ColorTone_MiddleGray`** *(float)* — **Middle Gray**: Curve key: the input value anchored at mid-gray output; lower values re-key brighter. 0.5 is neutral.
- **`EFX_ColorTone_HighlightRollOff`** *(float)* — **Highlight Roll-Off**: Extra shoulder compression above mid-white: softens the final stops toward white for all operators. 0 keeps the operator curve untouched.
- **`EFX_ColorTone_PiecewiseToeStrength`** *(float)* — **Piecewise Toe Strength**: Piecewise Filmic toe strength (Holland lineage): 1 (default) is linear from 0 to the toe length; above 1 crushes the toe (darker shadows); below 1 hardens toward a step function. Only consumed by Piecewise Filmic operator (index 7).
- **`EFX_ColorTone_PiecewiseToeLength`** *(float)* — **Piecewise Toe Length**: Piecewise Filmic toe length: how far the toe extends into the midtones. Only consumed by Piecewise Filmic operator (index 7).
- **`EFX_ColorTone_PiecewiseShoulderLength`** *(float)* — **Piecewise Shoulder Length**: Piecewise Filmic shoulder length: where the shoulder begins. Only consumed by Piecewise Filmic operator (index 7).
- **`EFX_ColorTone_PiecewiseShoulderStrength`** *(float)* — **Piecewise Shoulder Strength**: Piecewise Filmic shoulder strength: controls highlight compression. Only consumed by Piecewise Filmic operator (index 7).
- **`EFX_ColorTone_PiecewiseShoulderAngle`** *(float)* — **Piecewise Shoulder Angle**: Piecewise Filmic shoulder angle: the overshoot past the whitepoint. Only consumed by Piecewise Filmic operator (index 7).
- **`EFX_ColorTone_AdaptiveToe`** *(float)* — **Adaptive Toe**: Scene-luma-driven toe scaling (filmic-adaptation lineage): deepens the tonemap toe in bright scenes, preserves shadow detail in dark scenes. 0 keeps static toe.
- **`EFX_ColorTone_ShoulderStrength`** *(float)* — **Shoulder Strength**: Shoulder aggression of the Parametric Filmic operator. Neutral for the other operators.
- **`EFX_ColorTone_ToeStrength`** *(float)* — **Toe Strength**: Toe depth of the Parametric Filmic operator. Neutral for the other operators.
- **`EFX_ColorTone_BlackLevel`** *(float)* — **Black Level**: Input floor remap ahead of every operator: values at or below the level map to black, the rest rescales. 0 is neutral.
- **`EFX_ColorTone_HighlightDesaturation`** *(float)* — **Highlight Desaturation**: Pulls near-white highlight pixels toward neutral gray after the tone curve to tame colored clipping; ramps in above roughly half luma.

### Color Grading
- **`EFX_ColorTone_UseColorGrading`** *(bool)* — **Use Color Grading**: Master switch of the whole Color Grading stage; unchecked (default) circumvents all grading calculations at zero cost (including gamut mapping).
- **`EFX_ColorTone_Contrast`** *(float)* — **Contrast**: S-curve contrast around the pivot; above 1 blends toward canonical smoothstep, below 1 flattens. Per channel. Only active while Use color grading is checked.
- **`EFX_ColorTone_Saturation`** *(float)* — **Saturation**: Mix between the color and its luminance: 0 monochrome, 1 unchanged, 2 doubled saturation.
- **`EFX_ColorTone_Vibrance`** *(float)* — **Vibrance**: Saturation-weighted chroma boost: the less saturated a pixel already is, the more it gains; negative values desaturate.
- **`EFX_ColorTone_VibranceBalance`** *(float3)* — **Vibrance Balance**: Per-channel weighting of the Vibrance dial (the tonemapping-reference RGB balance); neutral white (1,1,1) applies uniformly, lowering a channel protects it from the boost.
- **`EFX_ColorTone_HuePaletteHeader`** *(int/radio)* — *(inert section label "Hue Palette")*: the sixteen dials below are the per-hue palette stage (8 hue bands × saturation/exposure).
- **`EFX_ColorTone_HueRedSaturation`** / **`HueOrangeSaturation`** / **`HueYellowSaturation`** / **`HueGreenSaturation`** / **`HueAquaSaturation`** / **`HueBlueSaturation`** / **`HuePurpleSaturation`** / **`HueMagentaSaturation`** *(float each)* — **<Band> Saturation**: Hue Palette band — shifts saturation of that band's keyed content (0 neutral, +1 full saturation, −1 toward gray).
- **`EFX_ColorTone_HueRedExposure`** / **`HueOrangeExposure`** / **`HueYellowExposure`** / **`HueGreenExposure`** / **`HueAquaExposure`** / **`HueBlueExposure`** / **`HuePurpleExposure`** / **`HueMagentaExposure`** *(float each)* — **<Band> Exposure**: Hue Palette band — exposure gain of that band's keyed content in stops (0 neutral, +1 ~+2 stops, −1 ~−2 stops).
- **`EFX_ColorTone_Gamma`** *(float)* — **Gamma**: Display gamma correction of the graded result; values above 1 brighten the midtones.
- **`EFX_ColorTone_Temperature`** *(float)* — **Color Temperature**: Warm/cool white-balance axis: positive warms (red up, blue down), negative cools. Linear channel-gain approximation of the Kelvin axis.
- **`EFX_ColorTone_Tint`** *(float)* — **Tint**: Green/magenta axis: positive shifts toward green, negative toward magenta.
- **`EFX_ColorTone_ShadowColor`** *(float3)* — **Shadow Color**: Multiplicative split-tone color for the shadow band (band weights are smooth luminance windows). Neutral white disables the band.
- **`EFX_ColorTone_MidtoneColor`** *(float3)* — **Midtone Color**: Multiplicative split-tone color for the midtone band. Neutral white disables the band.
- **`EFX_ColorTone_HighlightColor`** *(float3)* — **Highlight Color**: Multiplicative split-tone color for the highlight band. Neutral white disables the band.
- **`EFX_ColorTone_ShadowExposure`** / **`MidtoneExposure`** / **`HighlightExposure`** *(float each)* — **<Zone> Exposure**: Per-zone exposure (the SMH lineage); 0 is neutral (bit-identical).
- **`EFX_ColorTone_ShadowContrast`** / **`MidtoneContrast`** / **`HighlightContrast`** *(float each)* — **<Zone> Contrast**: Per-zone contrast (the SMH lineage); 1.0 is neutral.
- **`EFX_ColorTone_LiftColor`** *(float3)* — **Lift Color**: LiftGammaGain shadow tint (REGRADE lineage): per-channel RGB color added to shadows via ASC-CDL slope-offset-power. Neutral gray (0.5) at strength 0 is bit-identical.
- **`EFX_ColorTone_GammaColor`** *(float3)* — **Gamma Color**: LiftGammaGain midtone tint (REGRADE lineage): per-channel RGB gamma shift for midtones. Neutral gray (0.5) at strength 0 is bit-identical.
- **`EFX_ColorTone_GainColor`** *(float3)* — **Gain Color**: LiftGammaGain highlight tint (REGRADE lineage): per-channel RGB gain for highlights. Neutral gray (0.5) at strength 0 is bit-identical.
- **`EFX_ColorTone_LGGStrength`** *(float)* — **LGG Strength**: LiftGammaGain master strength (REGRADE lineage); 0 bypasses the LGG stage (bit-identical), 1 applies full per-channel lift/gamma/gain grading.
- **`EFX_ColorTone_SplitBalance`** *(float)* — **Split-Tone Balance**: Split-tone zone balance (REGRADE lineage): shifts the shadow/highlight zone boundary; 0 keeps default boundaries.
- **`EFX_ColorTone_LabA`** *(float)* — **Lab a* (Green-Red)**: CIE Lab a* axis adjustment (REGRADE lineage); brightness-independent. 0 is neutral.
- **`EFX_ColorTone_LabB`** *(float)* — **Lab b* (Blue-Yellow)**: CIE Lab b* axis adjustment (REGRADE lineage); brightness-independent. 0 is neutral.
- **`EFX_ColorTone_FilmLook`** *(int)* — **Film Look**: The Film Look LUT collection — 52 film-stock emulation looks baked from the '.cube' 3D LUT collection into the suite's packed panel atlas (`EFX_ColorTone_FilmLookAtlas`, 52x2704 RGBA8 - fifty-two 52x52 panels stacked in combo order), sampled trilinearly through the same display-referred pipeline (Off / Agfa Precisa 100 / Agfa Ultra Color 100 / Agfa Vista 200 / the Fuji, Jodak/Kodak, Lomography and Polaroid stocks through Polaroid Time Zero Expired); the former six analytical grades (Print Contrast, Bleach Bypass, Teal & Amber, Silver Retention, Night Exterior) were replaced by the LUT-baked collection that behaves exactly like them.
- **`EFX_ColorTone_FilmLookStrength`** *(float)* — **Film Look Strength**: Mix of the selected film-look LUT grade into the graded image; 0 bypasses the look.
- **`EFX_ColorTone_GamutCompression`** *(float)* — **Gamut Mapping**: Luminance-preserving gamut mapping, applied as the final grading operation before the LUT stage: compresses out-of-range chroma toward the luminance axis; 0 lets channels clip independently.

### Blending
- **`EFX_ColorTone_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, uses its own Blend mode/Opacity instead of framework globals; disabled by default.
- **`EFX_ColorTone_Blend`** *(int)* — **Blend Mode**: Composite method for the display-transformed result (Normal through Hard Mix separable + W3C non-separable modes).
- **`EFX_ColorTone_Opacity`** *(float)* — **Opacity**: Final mix between the game image and the processed result.

### Film Grain

- **`EFX_ColorTone_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_ColorTone_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_ColorTone_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_ColorTone_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_ColorTone_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_ColorTone_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_ColorTone_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_ColorTone_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_ColorTone_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, uses its own Depth Buffer values instead of framework globals; disabled by default.
- **`EFX_ColorTone_DepthLayer`** *(int)* — **Depth Range**: Limits where the processed result contributes, in normalized linearized depth; mask controls only the final contribution (global color transforms).
- **`EFX_ColorTone_DepthNear`** *(float)* — **Near Depth Layer**: Near culling point for the Custom Range preset (0 = near plane).
- **`EFX_ColorTone_DepthFar`** *(float)* — **Far Depth Layer**: Far culling point for the Custom Range preset (1 = far plane / sky).
- **`EFX_ColorTone_DepthCull`** *(float)* — **Culling Softness**: Width of the smooth transition at both culling points; 0 produces a hard step.

### Debanding & Dithering
- **`EFX_ColorTone_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses its own Debanding & Dithering values instead of framework globals; disabled by default.
- **`EFX_ColorTone_DebandMode`** *(int)* — **Debanding System**: Per-effect debanding selector (Off / Standard / Advanced); only applies while Override is enabled.
- **`EFX_ColorTone_DebandStrength`** *(float)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull this effect's output toward the local average.
- **`EFX_ColorTone_DebandThreshold`** *(float)* — **Banding Detection Threshold**: Banding detection threshold in LSB units of the resolved output bit depth.
- **`EFX_ColorTone_DebandSampling`** *(int)* — **Sampling Quality**: Per-effect sampling quality (Performance/Balanced 4 taps, Quality/Ultra 8 taps, Global follows framework).
- **`EFX_ColorTone_DitherMode`** *(int)* — **Dithering System**: Per-effect dithering selector (Off / Ordered 8×8 Bayer / Blue Noise). Ordered is spatially stable; Blue Noise is frame-cycled, bounded to half an LSB.
- **`EFX_ColorTone_DitherStrength`** *(float)* — **Dithering Strength**: 1.0 is the classic full-scale dither (±0.5 LSB of the resolved output bit depth).
- **`EFX_ColorTone_OutputBitDepth`** *(int)* — **Output Bit Depth**: Per-effect output bit depth (Auto / 6-bit / 8-bit / 10-bit / 16-bit).

### Debug
- **`EFX_ColorTone_Debug`** *(int)* — **Debug View**: Diagnostic views; 0–5 shared EchelonFX debug contract, 6 Implementation Identifier, 7 Tone-Mapping Output, 8 Color-Grading Transform, 9 Gamut-Mapping Signal, 10 LUT Contribution, 11 Film-Look Contribution, 12–14 Debanding & Dithering diagnostics.

---

## EchelonFX_LocalContrast

*EchelonFX Local Contrast — wide-radius local and general contrast enhancement, split out of EchelonFX_Sharpening.fx into its own dedicated effect file.*

**Implementation selector** — `EFX_LC_Implementation` — *Implementation*:
0. Local Contrast — gated wide-radius unsharp mask.
1. Contrast-Adaptive Detail Clamp — rational gain + envelope clamp.
2. Noise-Aware Detail Recovery — noise-gated detail amplification.
3. Edge-Protective Kuwahara — variance-weighted quadrant means make the detail source edge-respecting by construction.
4. CLAHE Luma Normalization — per-block min/mean/max range normalization with a contrast floor and optional S-curve.
5. Amplitude-Gated Contrast — edge-avoiding average with a piecewise-cosine gain curve over detail amplitude.
6. Exposure-Fusion Contrast — multi-exposure weighted fusion recovering highlight/shadow detail.

### Local Contrast
- **`EFX_LC_Implementation`** *(int)* — **Implementation**: Wide-radius local/general contrast method selector; 7 implementations (descriptions above).
- **`EFX_LC_Quality`** *(int)* — **Quality**: Analysis quality for every implementation: unsharp-family adds dilation rings, Kuwahara widens variance support, CLAHE analyzes larger blocks, Amplitude-Gated joins diagonal gates, Exposure-Fusion evaluates more exposures; Global follows framework.
- **`EFX_LC_Strength`** *(float)* — **Strength**: Detail amplification applied to the wide-radius contrast residual; each implementation shapes the gain differently; 0 returns the untouched source in every blend mode (the shared Detail exact-identity bypass; the CLAHE statistics pass folds out too).
- **`EFX_LC_Intensity`** *(float)* — **Intensity**: Response shaping shared by every implementation: direct response scale (0.25× at 0 to 1.75× at 1, neutral at 0.5); 0.5 is default reference.
- **`EFX_LC_DetailRadius`** *(float)* — **Radius (Pixels)**: Scales pixel offsets of the analysis neighborhood for the implementations their tooltips name (everything except CLAHE); larger widens contrast band.
- **`EFX_LC_Detail`** *(float)* — **Detail**: Fine-versus-broad balance shared by every implementation; neutral at 0.5.
- **`EFX_LC_EdgeProtection`** *(float)* — **Edge Protection**: Strength of edge/halo gating shared by unsharp-family, Kuwahara and Amplitude-Gated modes; CLAHE and Exposure-Fusion do not use a high-pass edge gate; 0.5 reference.
- **`EFX_LC_HighlightThreshold`** *(float)* — **Highlight Threshold**: Luma above which enhancement fades out over soft knee (up to 0.2 wide); 1.0 disables highlight protection.
- **`EFX_LC_ShadowThreshold`** *(float)* — **Shadow Threshold**: Luma below which enhancement fades in over soft knee; 0.0 disables shadow protection.

### Blending
- **`EFX_LC_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, effect uses its own Blend/Opacity instead of framework globals; disabled by default.
- **`EFX_LC_Blend`** *(int)* — **Blend Mode**: Composite method for the enhanced layer; Normal through Hard Mix (23 modes incl. W3C non-separable).
- **`EFX_LC_Opacity`** *(float)* — **Opacity**: Final mix between the game image and the enhanced result.

### Film Grain

- **`EFX_LC_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_LC_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_LC_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_LC_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_LC_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_LC_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_LC_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_LC_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_LC_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, effect uses own Depth Buffer values instead of framework globals; disabled by default.
- **`EFX_LC_DepthLayer`** *(int)* — **Depth Range**: Limits where effect renders in normalized linearized depth; Full Screen / Foreground / Midground / Background / Midground+Background / Custom Range.
- **`EFX_LC_DepthNear`** *(float)* — **Near Depth Layer**: Near culling point for Custom Range (0 = near plane); ignored by other presets.
- **`EFX_LC_DepthFar`** *(float)* — **Far Depth Layer**: Far culling point for Custom Range (1 = far plane / sky); ignored by other presets.
- **`EFX_LC_DepthCull`** *(float)* — **Culling Softness**: Width of smooth transition at both culling points; 0 hard step, larger feathers boundaries.

### Debanding & Dithering
- **`EFX_LC_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, effect uses own D&D values instead of framework globals; disabled by default.
- **`EFX_LC_DebandMode`** *(int)* — **Debanding System**: Off / Standard (one pass) / Advanced (two passes, second at doubled radius).
- **`EFX_LC_DebandStrength`** *(float)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull output toward local average; applies only while Override enabled.
- **`EFX_LC_DebandThreshold`** *(float)* — **Banding Detection Threshold**: LSB units of resolved output bit depth.
- **`EFX_LC_DebandSampling`** *(int)* — **Sampling Quality**: Performance/Balanced (4 taps) vs Quality/Ultra (8 taps, Ultra fades acceptance); Global follows framework.
- **`EFX_LC_DitherMode`** *(int)* — **Dithering System**: Off / Ordered (8×8 Bayer) / Blue Noise; Ordered is spatially stable, Blue Noise is frame-cycled, bounded to half LSB.
- **`EFX_LC_DitherStrength`** *(float)* — **Dithering Strength**: 1.0 is classic full-scale dither (±0.5 LSB).
- **`EFX_LC_OutputBitDepth`** *(int)* — **Output Bit Depth**: Auto resolves through ReShade runtime macros; manual entries override.

### Debug
- **`EFX_LC_Debug`** *(int)* — **Debug View**: 0–5 shared EchelonFX debug contract, 6 shows active implementation's diagnostic mask, 7–9 shared Debanding & Dithering diagnostics.

---

## EchelonFX_Sharpening

*EchelonFX Sharpening — pure spatial sharpening in a dedicated single-pass detail effect.*

**Implementation selector** — `EFX_Sharp_Implementation` — *Implementation*:
0. Adaptive Contrast — gated unsharp mask.
1. High-Pass Residual — plain unsharp amplification.
2. Edge-Adaptive Amplification — contrast-adaptive (CAS-style) filter.
3. Weighted Neural-Style Residual — fixed hand-derived 3×3 weight set.
4. Directional Edge Sharpening — orientation-selective 5-tap unsharp with local-contrast-increase gating and luma-scaled strength (NIS NVSharpen methodology).
5. Multi-Scale Residual — fine + coarse Gaussian frequency bands with edge response and shadow recovery (residual decomposition methodology).
6. Robust Contrast Adaptive (RCAS) — FSR clip-solved negative-lobe sharpener with a built-in noise gate; cannot ring or overshoot by construction, so dedicated anti-ringing/anti-haloing limiters are superseded.
7. Variable-Sigma (NVGFE) — NVIDIA GFE image-sharpening methodology: variable-sigma 3×3 convolution with squared-range denoise gate and highlight/shadow falloff.
8. Local-Laplacian Sharpen — shapes detail through a bounded sin+tanh bump remap of each pixel against its Gaussian base; envelope-bounded so cannot ring like an unsharp mask.

### Sharpening
- **`EFX_Sharp_Implementation`** *(int)* — **Implementation**: Spatial sharpening algorithm selector; 9 implementations (descriptions above).
- **`EFX_Sharp_Quality`** *(int)* — **Quality**: Analysis quality for every implementation: analysis neighborhood adds dilation rings (1 axial / +diagonal / +second dilated / +third; RCAS clamps its fetch to ring 1 at every tier); per-impl staging; Global follows framework.
- **`EFX_Sharp_Strength`** *(float)* — **Strength**: Detail amplification applied to the sharpening residual; each implementation shapes the gain differently; 0 returns the untouched source in every blend mode (the shared Detail exact-identity bypass).
- **`EFX_Sharp_Intensity`** *(float)* — **Intensity**: Response shaping shared by every implementation: direct scale 0.25× at 0 to 1.75× at 1, neutral at 0.5.
- **`EFX_Sharp_Radius`** *(float)* — **Radius (Pixels)**: Scales pixel offsets of analysis neighborhood for every implementation (incl. Local-Laplacian base taps jointly with quality scale).
- **`EFX_Sharp_Detail`** *(float)* — **Detail**: Fine-versus-broad balance shared by every implementation except RCAS; neutral at 0.5.
- **`EFX_Sharp_EdgeProtection`** *(float)* — **Edge Protection**: Strength of edge gating applied before shared limiters; RCAS consumes neither this nor Detail (clip-solved lobe supersedes both).
- **`EFX_Sharp_AntiRinging`** *(float)* — **Anti-Ringing**: Clamps residual to the center + ring-1 (axial, + diagonal from Balanced) luma envelope — the dilated rings never enter it (limit 2× at 0 loose down to 0.5× at 1 tight); does not apply to RCAS.
- **`EFX_Sharp_AntiHaloing`** *(float)* — **Anti-Haloing**: Soft-knee halo suppression bounds residual magnitude against local contrast; does not apply to RCAS.
- **`EFX_Sharp_DepthEdgeMask`** *(float)* — **Depth-Edge Mask**: Depth-gradient silhouette mask (the sharpening-reference lineage): suppresses sharpening at depth discontinuities; 0 default bit-identical, 1 full suppression.
- **`EFX_Sharp_DepthEdgeSensitivity`** *(float/slider)* — **Depth-Edge Sensitivity**: Sensitivity of the Depth-Edge Mask's silhouette detection — the relative depth-gradient driver's gain (previously \1). Lower demands a steeper depth step before the mask engages; higher engages on shallower steps. Range 10–200, step 5, default 50. Active only while Depth-Edge Mask > 0.
- *(removed)* **`EFX_Sharp_HDRPipeline`** — the "HDR Linear Pipeline" toggle was removed: its endpoint-delta linear construction algebraically reduces to the display-referred composite (an identity everywhere, paying two pow round-trips per pixel when enabled), so the control was nonfunctional and misleading.
- **`EFX_Sharp_FireflySuppression`** *(float)* — **Firefly Suppression**: Isolated-spike suppression (the neural-sharpening lineage): detects single-pixel spikes brighter/darker than ALL neighbors and suppresses residual there; 0 default bit-identical, 1 full suppression.
- **`EFX_Sharp_LaplacianRemapStrength`** *(float)* — **Local-Laplacian Remap Strength**: Strength of the sin+tanh bump remapping the CENTER pixel against its 4-tap Gaussian base for Local-Laplacian (the adaptive-sharpening lineage); only consumed by impl #8.
- **`EFX_Sharp_HighlightThreshold`** *(float)* — **Highlight Threshold**: Luma above which sharpening residual fades out over soft knee (up to 0.2 wide); 1.0 default disables protection (bit-identical).
- **`EFX_Sharp_ShadowThreshold`** *(float)* — **Shadow Threshold**: Luma below which sharpening residual fades in over soft knee; 0.0 default disables protection (bit-identical).

### Blending
- **`EFX_Sharp_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, effect uses own Blend/Opacity instead of framework globals; disabled by default.
- **`EFX_Sharp_Blend`** *(int)* — **Blend Mode**: Composite method for the sharpened layer; Normal through Hard Mix (23 modes incl. W3C non-separable).
- **`EFX_Sharp_Opacity`** *(float)* — **Opacity**: Final mix between game image and sharpened result.

### Film Grain

- **`EFX_Sharp_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_Sharp_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_Sharp_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_Sharp_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_Sharp_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_Sharp_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_Sharp_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_Sharp_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_Sharp_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, effect uses own Depth Buffer values instead of framework globals; disabled by default.
- **`EFX_Sharp_DepthLayer`** *(int)* — **Depth Range**: Limits where effect renders in normalized linearized depth; 6 presets incl. Custom Range.
- **`EFX_Sharp_DepthNear`** *(float)* — **Near Depth Layer**: Near culling point for Custom Range (0 = near plane); ignored by other presets.
- **`EFX_Sharp_DepthFar`** *(float)* — **Far Depth Layer**: Far culling point for Custom Range (1 = far plane / sky); ignored by other presets.
- **`EFX_Sharp_DepthCull`** *(float)* — **Culling Softness**: Width of smooth transition at both culling points; 0 hard step.

### Debanding & Dithering
- **`EFX_Sharp_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, effect uses own D&D values instead of framework globals; disabled by default.
- **`EFX_Sharp_DebandMode`** *(int)* — **Debanding System**: Off / Standard (one pass) / Advanced (two passes, second at doubled radius).
- **`EFX_Sharp_DebandStrength`** *(float)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull output toward local average.
- **`EFX_Sharp_DebandThreshold`** *(float)* — **Banding Detection Threshold**: LSB units of resolved output bit depth.
- **`EFX_Sharp_DebandSampling`** *(int)* — **Sampling Quality**: Performance/Balanced (4 taps) vs Quality/Ultra (8 taps); Global follows framework.
- **`EFX_Sharp_DitherMode`** *(int)* — **Dithering System**: Off / Ordered (8×8 Bayer) / Blue Noise.
- **`EFX_Sharp_DitherStrength`** *(float)* — **Dithering Strength**: 1.0 is classic full-scale dither (±0.5 LSB).
- **`EFX_Sharp_OutputBitDepth`** *(int)* — **Output Bit Depth**: Auto resolves through ReShade runtime macros; manual entries override.

### Debug
- **`EFX_Sharp_Debug`** *(int)* — **Debug View**: 0–5 shared EchelonFX debug contract, 6 shows edge/residual mask, 7–9 shared Debanding & Dithering diagnostics.

---

## EchelonFX_Relief

*EchelonFX image-space relief/emboss — dedicated screen-space relief effect.*

**Implementation selector** — `EFX_Relief_Implementation` — *Implementation*:
0. Color-Derived Relief — edge-aware luma-heightfield normal + Lambert shading.
1. Depth-Gradient Relief — planar-proxy depth normal + Lambert (Intensity scales the reconstructed slope, Contrast scales the Lambert shading range, Radius widens the tap spacing together with Relief Scale).
2. Directional Emboss — second-difference emboss steered by the light direction (with the retired Emboss Detail pedestal as a Height-driven component; Intensity applies the direct response scale, Detail scales the centered tap profile's spread).
3. Smart Emboss (Contrast-Weighted) — local-contrast-weighted diagonal differences.
4. Parallax Height Relief — luma heightfield parallax UV displacement with occlusion-weighted stepping, light-facing slope micro-shading and displacement-fade compositing (screen-space parallax approximation, not true POM).

### Relief
- **`EFX_Relief_Implementation`** *(int)* — **Implementation**: Relief technique selector; 5 implementations (descriptions above).
- **`EFX_Relief_Quality`** *(int)* — **Quality**: Scales gradient sample spacing via shared quality scale; supersamples directional emboss profile, widens smart-emboss support, refines parallax stepping (4/8/12/16 steps + POM-style intersection refinement at every tier); Global follows framework.
- **`EFX_Relief_Strength`** *(float)* — **Strength**: Relief/emboss intensity; 0 returns the untouched source in every blend mode (the shared Detail exact-identity bypass), 1 applies full response; higher pushes further on color/depth/directional-emboss paths while Smart/Parallax max at 1.
- **`EFX_Relief_Intensity`** *(float)* — **Intensity**: Response shaping shared by all implementations (color-field gradient-to-normal gain, depth-normal slope gain, directional-emboss response scale and guard floor, smart-emboss weighting floor, parallax height response curve); 0.5 neutral reference.
- **`EFX_Relief_Contrast`** *(float)* — **Contrast**: Contrast adaptivity of relief source (color-gradient flat-area protection, Lambert shading range of the color/depth paths — the default 0.65..1.25 sweep at 0.5, emboss response compression, smart-emboss weighted-tap engagement, parallax heightfield conditioning); 0.5 neutral reference.
- **`EFX_Relief_Scale`** *(float)* — **Relief Scale**: Scales sample spacing of gradient/normal and emboss taps on top of quality scale; Parallax displaces instead (reach governed by Relief Scale together with Radius and Height).
- **`EFX_Relief_Radius`** *(float)* — **Radius (Pixels)**: Scales tap offsets of emboss and smart-emboss paths, the depth-gradient normal's neighbor spacing (together with Relief Scale) and the parallax displacement distance (together with Relief Scale and Height).
- **`EFX_Relief_Detail`** *(float)* — **Detail**: Fine-versus-broad balance: normal paths blend second gradient at 2× spacing weighted by this control; directional emboss scales its centered tap profile's reach (0.5× at 0 to 1.5× at 1); parallax scales its light-facing slope micro-shading gain.
- **`EFX_Relief_Height`** *(float)* — **Height**: Heightfield amplitude shared by every implementation; scales pseudo-normal slope via shared exponential gain (1.0× default at 0.5, 0.25× at 0 to 4× at 1); Directional Emboss drives luma pedestal linearly; Parallax maps to max displacement (0 to 24 px at Relief Scale and Radius 1 and full Strength, capped 32 px).
- **`EFX_Relief_LightingAngle`** *(float)* — **Lighting Angle**: Rotates relief light direction from the default (0 degrees); positive clockwise, negative counter-clockwise; 0 reproduces calibrated fixed-direction behavior; applies to Color-Derived, Depth-Gradient (Lambert), Directional Emboss and Parallax (displacement direction and slope micro-shading); not used by Smart Emboss.
- **`EFX_Relief_HaloGuardLimit`** *(float/slider)* — **Halo Guard**: The emboss halo-guard limit — the +/- envelope around the source that Directional Emboss and Smart Emboss outputs are clamped to (the entire output envelope of the two emboss implementations; previously the fixed 0.15 constant). Lower keeps the emboss tighter to the source; higher allows deeper grooves with rising halo risk. Range 0–0.5, step 0.01, default 0.15. Inert for the Lambert and parallax paths.
- **`EFX_Relief_LightElevation`** *(float/slider)* — **Light Elevation**: The relief light's elevation above the image plane (the light direction's z component; previously the fixed 0.8) — how much surface slope converts to diffuse swing in the Lambert paths. Lower grazes (dramatic raking light), higher presses overhead (softer, more even shading). Range 0.1–0.95, step 0.01, default 0.8. Applies to Color-Derived and Depth-Gradient Relief only.

### Blending
- **`EFX_Relief_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, effect uses own Blend/Opacity instead of framework globals; disabled by default.
- **`EFX_Relief_Blend`** *(int)* — **Blend Mode**: Composite method for relief layer; Normal through Hard Mix (23 modes incl. W3C non-separable).
- **`EFX_Relief_Opacity`** *(float)* — **Opacity**: Final mix between game image and relief-shaded result.

### Film Grain

- **`EFX_Relief_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_Relief_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_Relief_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_Relief_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_Relief_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_Relief_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_Relief_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_Relief_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_Relief_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, effect uses own Depth Buffer values instead of framework globals; disabled by default.
- **`EFX_Relief_DepthLayer`** *(int)* — **Depth Range**: Limits where effect renders in normalized linearized depth; 6 presets incl. Custom Range.
- **`EFX_Relief_DepthNear`** *(float)* — **Near Depth Layer**: Near culling point for Custom Range (0 = near plane); ignored by other presets.
- **`EFX_Relief_DepthFar`** *(float)* — **Far Depth Layer**: Far culling point for Custom Range (1 = far plane / sky); ignored by other presets.
- **`EFX_Relief_DepthCull`** *(float)* — **Culling Softness**: Width of smooth transition at both culling points; 0 hard step.

### Debanding & Dithering
- **`EFX_Relief_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, effect uses own D&D values instead of framework globals; disabled by default.
- **`EFX_Relief_DebandMode`** *(int)* — **Debanding System**: Off / Standard / Advanced.
- **`EFX_Relief_DebandStrength`** *(float)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull output toward local average.
- **`EFX_Relief_DebandThreshold`** *(float)* — **Banding Detection Threshold**: LSB units of resolved output bit depth.
- **`EFX_Relief_DebandSampling`** *(int)* — **Sampling Quality**: Performance/Balanced (4 taps) vs Quality/Ultra (8 taps); Global follows framework.
- **`EFX_Relief_DitherMode`** *(int)* — **Dithering System**: Off / Ordered (8×8 Bayer) / Blue Noise.
- **`EFX_Relief_DitherStrength`** *(float)* — **Dithering Strength**: 1.0 is classic full-scale dither (±0.5 LSB).
- **`EFX_Relief_OutputBitDepth`** *(int)* — **Output Bit Depth**: Auto resolves through ReShade runtime macros; manual entries override.

### Debug
- **`EFX_Relief_Debug`** *(int)* — **Debug View**: 0–5 shared EchelonFX debug contract, 6 shows active implementation's relief info (blended pseudo-normal, emboss response, contrast-weighted response or parallax heightfield; magenta when depth-gradient path selected but depth unavailable), 7–9 shared Debanding & Dithering diagnostics.

---

## EchelonFX_Clarity

*EchelonFX_Clarity.fx — midtone-keyed wide-radius luminance clarity.*

**Implementation selector** — `EFX_Clarity_Implementation` — *Implementation*:
0. Midtone-Keyed Gather — the classic clarity: the shaped mask ((luma + (1 − wide luma)) / 2, exact-neutral 0.5 at uniform areas) resolves through the response-curve balance and applies as an additive midtone-keyed deviation of the center from its wide local average (the clarity control model, re-derived).
1. Octave Punch — two gather rings one octave apart (coarse spacing is 4× fine spacing, the fixed SM3-affordable stand-in for the reference multi-octave pyramid), mixed with radius-shaped weights, shaped through the shared Halo Balance response curve and gated by band-discrepancy halo suppression (two bands must agree before response engages) (the clarity-reference methodology, concepts only).
2. Blend-Curve Clarity — the shaped mask applied through the classic soft-light equation on luminance (scalar form of shared EFX_Blend mode-5), the W3C pegged curve whose 0.5 mask is the exact identity (the blend-mode lineage collapsed to its one named curve).

### Clarity
- **`EFX_Clarity_Implementation`** *(int)* — **Implementation**: Active clarity implementation; all three share unified contract; no None entry (Strength-0 uniform-coherent bypass). Clarity Mask and Luma Base diagnostics stay live at Strength 0.
- **`EFX_Clarity_Quality`** *(int)* — **Quality**: Sampling fidelity of clarity gather: ring taps (4/8/12/16) grow per tier, gather spacing scales 0.75×/1.0×/1.25×/1.5×; Octave Punch runs two rings (doubles tap count); Global follows framework; artistic settings never modified.
- **`EFX_Clarity_Strength`** *(float)* — **Strength**: Master mix of whole effect: 0 leaves image untouched for every implementation (gathers fold out), 1 full clarity response, above 1 deliberate overdrive; 0 returns the exact untouched frame in every blend mode (the shared Detail exact-identity bypass held by every Detail effect).
- **`EFX_Clarity_Intensity`** *(float)* — **Intensity**: Response shaping shared by every implementation: direct response scale (0.25× at 0 to 1.75× at 1, exactly neutral at the 0.5 reference) applied on top of Strength.
- **`EFX_Clarity_Radius`** *(float)* — **Radius**: Halo width in multiples of base gather spacing; higher reads broader softer punch, lower tightens toward local-contrast territory; Octave Punch coarse ring at 4× this spacing.
- **`EFX_Clarity_MidtoneLow`** *(float)* — **Midtone Range Low**: Low bound of midtone key window in luma; pixels below fade out over feather 20% of bound (BlendIf convention); 0 disables low exclusion entirely.
- **`EFX_Clarity_MidtoneHigh`** *(float)* — **Midtone Range High**: High bound of midtone key window in luma; pixels above fade out over same feather; 1 disables high exclusion entirely; collapsed window (Low = High) yields small bounded bump, never NaN.
- **`EFX_Clarity_HaloBalance`** *(float)* — **Halo Balance**: Skews shaped response between darkening and brightening halo sides via quintic response curve; 0 darkening side, 1 brightening side, 0.5 symmetric (shipped character); every implementation consumes the curve (Octave Punch routes its octave-mixed band through the same shaped mask).
- **`EFX_Clarity_EdgeProtection`** *(float)* — **Edge Protection**: Edge-aware tap rejection in clarity gather (shared Common-core ring machinery): taps weighted down when color differs from center so wide halo stops bleeding across strong object edges; 0 keeps gather raw.

### Blending
- **`EFX_Clarity_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, effect uses own Blend/Opacity instead of framework globals; disabled by default.
- **`EFX_Clarity_Blend`** *(int)* — **Blend Mode**: Composite method for clarity result; Normal through Hard Mix (23 modes incl. W3C non-separable).
- **`EFX_Clarity_Opacity`** *(float)* — **Opacity**: Final mix between game image and composited clarity result.

### Film Grain

- **`EFX_Clarity_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_Clarity_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_Clarity_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_Clarity_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_Clarity_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_Clarity_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_Clarity_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_Clarity_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_Clarity_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, effect uses own Depth Buffer values instead of framework globals; disabled by default.
- **`EFX_Clarity_DepthLayer`** *(int)* — **Depth Range**: Limits where clarity result contributes in normalized linearized depth (clarity math never samples depth, mask controls only final contribution); 6 presets incl. Custom Range.
- **`EFX_Clarity_DepthNear`** *(float)* — **Near Depth Layer**: Near culling point for Custom Range (0 = near plane); ignored by other presets.
- **`EFX_Clarity_DepthFar`** *(float)* — **Far Depth Layer**: Far culling point for Custom Range (1 = far plane / sky); ignored by other presets.
- **`EFX_Clarity_DepthCull`** *(float)* — **Culling Softness**: Width of smooth transition at both culling points; 0 hard step.

### Debanding & Dithering
- **`EFX_Clarity_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, effect uses own D&D values instead of framework globals; disabled by default.
- **`EFX_Clarity_DebandMode`** *(int)* — **Debanding System**: Off / Standard / Advanced; stage skipped entirely while both systems Off.
- **`EFX_Clarity_DebandStrength`** *(float)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull output toward local average.
- **`EFX_Clarity_DebandThreshold`** *(float)* — **Banding Detection Threshold**: LSB units of resolved output bit depth.
- **`EFX_Clarity_DebandSampling`** *(int)* — **Sampling Quality**: Performance/Balanced (4 taps) vs Quality/Ultra (8 taps); Global follows framework.
- **`EFX_Clarity_DitherMode`** *(int)* — **Dithering System**: Off / Ordered (8×8 Bayer) / Blue Noise.
- **`EFX_Clarity_DitherStrength`** *(float)* — **Dithering Strength**: 1.0 is classic full-scale dither (±0.5 LSB).
- **`EFX_Clarity_OutputBitDepth`** *(int)* — **Output Bit Depth**: Auto resolves through ReShade runtime macros; manual entries override.

### Debug
- **`EFX_Clarity_Debug`** *(int)* — **Debug View**: 0–5 shared EchelonFX debug contract (views 3–4 fold in blending/depth-range contributions), 6 shows midtone-keyed clarity mask (Octave Punch shows the same shaped mask over its octave-mixed band), 7 wide luma base (Octave Punch shows octave-mixed band), 8 implementation identifier color bar (gray bypassed, white Midtone-Keyed Gather, cyan Octave Punch, amber Blend-Curve Clarity), 9–11 shared Debanding & Dithering diagnostics.

---

## EchelonFX_AmbientOcclusion

*EchelonFX screen-space ambient occlusion approximation.*

AmbientOcclusion exposes two implementation selectors. The deterministic selector in the primary group chooses the screen-space occlusion variant; the Ray Tracing selector (gated by *Enable Ray Tracing*) chooses the ray-marched visibility estimator.

**Deterministic Implementation selector** — `EFX_AO_Implementation` — *Implementation* (9 variants):
0. Compact SSAO
1. Horizon-Weighted SSAO
2. Multi-Radius SSAO
3. Depth-Bilateral AO
4. Short-Range Contact AO
5. Ground-Truth GTAO (the GTAO slice estimator)
6. Thickness-Aware Bitmask GTAO (the bitmask-GTAO lineage)
7. Solid-Angle GTAO (the multi-contact AO AO_TYPE=1 lineage): integrates the horizon angle subtended directly as (h1 - h0)/PI instead of the cosine-weighted arc form; smoother, less contrasty AO that is also faster in the integration step.
8. Multi-Layer GTAO (the two-layer composition lineage): two shared-core GTAO estimates at two radii - the Occlusion Radius for the broad ambient layer and the radius scaled by the Contact Radius Scale control for the near-field contact layer - composed as 1 - (1 - coarse) x (1 - contact), so broad ambient shadowing and tight contact darkening compose instead of a single radius compromising between them.

**Ray Tracing Implementation selector** — `EFX_AO_RTImplementation` — *Implementation* (7 RT estimators):
0. Stochastic Contact Rays — the ray reach matches the Occlusion Radius footprint, with a linear stride; tight contact occlusion in the ray-traced-AO lineage.
1. Long-Range Visibility Rays — a 2.5× reach with a quadratic (receiver-front-loaded) stride distribution and a reduced ray count; broad large-scale occlusion in the long-ray lineage.
2. Temporal Contact Rays — runs the Stochastic Contact Rays estimator and accumulates it over frames through the shared motion-vector provider of the Framework; the stochastic noise resolves over frames instead of standing still.
3. Exponential-March Contact Rays — (the exponential-march RTAO lineage) uses the shared exponential stride (strideMode 2, growth 1.35) that front-loads the near-field where AO is strongest, with an `exp(−normalizedDistance·15)` falloff wrapper where `normalizedDistance = hitDistance / depth` (the lineage's own normalization, matching `lumenite_RTAO` — a mild near-field weight that holds full strength through the contact band and rolls off gently into the far field).
4. Hi-Z Visibility Rays — (the long-range-LSAO lineage) marches a single cosine ray through a manually-reduced min-depth pyramid with conservative-stepping leaps; a fixed step budget covers far more ground than a linear or exponential stride.
5. Hemisphere Multi-Bounce Rays — spawns a secondary cosine ray at each primary hit surface and accumulates the combined multi-bounce visibility (1 − (1−primary)*(1−secondary)) over the bounce chain.
6. Temporal Hi-Z Visibility Rays — runs the Hi-Z Visibility Rays estimator and accumulates it over frames through the shared motion-vector provider of the Framework.

### Ambient Occlusion
- **`EFX_AO_Implementation`** *(int/combo)* — **Implementation**: Occlusion variant (see the deterministic list above).
- **`EFX_AO_Quality`** *(int/combo)* — **Quality**: Directional depth taps before adaptive reduction: 4/6/8/12 at Performance through Ultra; GTAO maps the ladder onto its slices × steps grid.
- **`EFX_AO_Radius`** *(float/slider)* — **Occlusion Radius**: View-relative occlusion radius; the screen-space kernel is derived as radius / pixel depth (capped near the camera).
- **`EFX_AO_DepthFalloff`** *(float/slider)* — **Depth Falloff**: Soft depth window for occluders, scaled by the receiver's own depth; samples beyond it fade out.
- **`EFX_AO_Strength`** *(float/slider)* — **Strength**: Maximum ambient occlusion darkening applied through the composite; 0 renders the effect fully neutral in every blend mode.
- **`EFX_AO_Intensity`** *(float/slider)* — **Intensity**: Occlusion intensity multiplier — fine-tunes shadow density on top of Strength (effective occlusion = Strength × Intensity). Default 1.0 (bit-identical).
- **`EFX_AO_LuminanceProtection`** *(float/slider)* — **Luminance Protection**: Reduces the occlusion term in extreme-luminance regions so AO does not over-darken crushed blacks or muddy highlights; 0 keeps full-strength (bit-identical).
- **`EFX_AO_Bias`** *(float/slider)* — **Depth Bias**: Depth offset subtracted from neighbor comparisons to keep surfaces from occluding themselves (view-depth units); neutral for the ray-traced estimator (its march's self-intersection guard takes over this role). Range 0–0.03, default 0.003.
- **`EFX_AO_HBAOViewBias`** *(float/slider)* — **HBAO+ View Bias**: The HBAO+ implementation's viewing-angle bias, subtracted from each slice's horizon angle before the occlusion accumulate — the main HBAO character knob (previously \1). Lower keeps more near-angle occlusion (prone to self-shadow banding on flat walls); higher cleans grazing angles further (contact shadows soften). Range 0–0.5, step 0.01, default 0.1. Inert for every other implementation.
- **`EFX_AO_NormalSmoothing`** *(float/slider)* — **Normal Smoothing**: edge-preserving smoothing of the reconstructed surface normals (the prefiltered-depth lineage: the mip-0 prepass blends four cross-section normals weighted by depth agreement); consumed by the GTAO implementations and the ray-traced estimator. Range 0–1, default 0 (single-cross reconstruction, bit-identical).
- **`EFX_AO_GTAOBitmaskHeader`** *(int/radio)* — *(inert section label)*: the setting below applies to the Thickness-Aware Bitmask GTAO implementation only.
- **`EFX_AO_GTAOThickness`** *(float/slider)* — **Occluder Thickness**: Assumed occluder thickness of the Thickness-Aware Bitmask GTAO implementation, in normalized view depth; large values converge to classic solid-horizon coverage.
- **`EFX_AO_GTAOFarFieldMips`** *(bool/toggle)* — **Far-Field Mip Sampling**: opt-in GTAO far-sample acceleration; horizon taps beyond four pixels fetch the shared Hi-Z min-depth pyramid at the matching level with a level-scaled confidence. Default off (full-resolution taps, bit-identical).
- **`EFX_AO_ContactRadiusScale`** *(float/slider)* — **Contact Radius Scale**: radius of the Multi-Layer GTAO implementation's contact layer, as a fraction of the Occlusion Radius. Range 0.05–1.0, default 0.25.
- **`EFX_AO_SourceAmbientRemoval`** *(float/slider)* — **Source Ambient Removal**: Increases the occlusion on bright pixels where the game's flat ambient is strongest, so the AO replaces rather than stacks on the engine's ambient; 0 keeps the default occlusion (bit-identical), 1 fully removes it there.

### Shadow Casting
- **`EFX_AO_Shadows`** *(bool)* — **Screen-Space Shadows**: Marches toward a screen-space light direction and darkens pixels occluded in depth, like an inverted god-ray layer; composes multiplicatively with the AO term.
- **`EFX_AO_ShadowDirectionX`** *(float/slider)* — **Light Direction X**: Horizontal screen-space direction toward the light.
- **`EFX_AO_ShadowDirectionY`** *(float/slider)* — **Light Direction Y**: Vertical screen-space direction toward the light.
- **`EFX_AO_ShadowDistance`** *(float/slider)* — **Shadow Distance**: Total screen-space march distance toward the light.
- **`EFX_AO_ShadowStrength`** *(float/slider)* — **Shadow Strength**: How strongly occluded pixels darken; 0 bypasses the shadow march entirely.
- **`EFX_AO_Penumbra`** *(float/slider)* — **Penumbra Softness**: Per-step march offsets widen quadratically with distance so occluder edges soften; 0 gives hard contact shadows.
- **`EFX_AO_ShadowSpread`** *(float/slider)* — **Shadow Spread & Scattering**: Reduces the occlusion term in already-dark regions (prevents deep-shadow crushing and detail loss) while preserving full occlusion in midtones, preserving full occlusion in bright regions where shadows are most visible. Lets raytraced shadows integrate naturally into bright areas without excessive darkening of the general environment. The attenuation is a luminance smoothstep (0.0→0.35): bright pixels keep full AO, deep shadows get AO reduced toward zero. 0 = no attenuation (full AO everywhere, bit-identical).
- **`EFX_AO_IndoorOutdoor`** *(float/slider)* — **Indoor/Outdoor Adaptation**: Depth-buffer classifier (shared `EFX_IndoorFactor` helper in `EchelonFX_RayTracing.fxh`, four cardinal 1px depth taps gated behind the slider — zero cost at default) that emphasizes the ray-traced AO estimator and this Shadow Casting directional march in enclosed spaces and restricts them in open areas where rays escape to sky and produce streak/band artifacts across vast depth ranges. Also adapts the Depth Bias (extra outdoor tolerance) and Depth Falloff (wider indoors ×1.4, narrower outdoors ×0.6). Applies equally to the Shadow Casting group and the AO ray-traced estimator through one `rtEmphasis` factor. 0 = disabled (bit-identical); 0.5 = reference strength; 1.0 = maximum indoor emphasis / outdoor restriction.

### Ray Tracing
- **`EFX_AO_RTEnable`** *(bool)* — **Enable Ray Tracing**: Replaces the deterministic estimator with the shared ray-traced visibility estimator: quality-scaled cosine-hemisphere rays marched through the depth buffer.
- **`EFX_AO_RTImplementation`** *(int/combo)* — **Implementation**: The ray-traced visibility estimator (see the RT list above).
- **`EFX_AO_RTFov`** *(float/slider)* — **Camera Field Of View**: Approximate vertical FoV (aspect-corrected) used to reconstruct view-space positions and the surface normal; serves the Ground-Truth GTAO implementation, the ring-based deterministic estimators' geometric-horizon weighting and the ray-traced estimators.
- **`EFX_AO_RTRayLength`** *(float/slider)* — **Ray Length**: Multiplier on the ray-traced estimator's reach, as multiples of the Occlusion Radius footprint converted to view units.
- **`EFX_AO_RTTemporalJitter`** *(bool)* — **Temporal Jitter**: Off = frame-stable fixed dither; On = golden-ratio phase decorrelates the pattern every frame (recommended for all RT implementations — all route through the temporal chain now).
- **`EFX_AO_HiZThickness`** *(float/slider)* — **Hi-Z Thickness Window**: Depth-thickness window of the Hi-Z Visibility Rays implementation, as a fraction of the current view depth; lower tightens the hit test, higher admits more geometry.
- **`EFX_AO_RTSpatialFilter`** *(float/slider)* — **Spatial Filter**: Strength of the depth-aware bilateral spatial filter applied to the temporally-resolved payload in the composite stage; 0 (default) = unfiltered, 1 = full smoothing, silhouette edges preserved.

### Adaptive Sampling
- **`EFX_AO_SamplingPolicy`** *(int/combo)* — **Sampling Policy**: Opt-in adaptive sample budgeting for the AO ring, the ray march, the GTAO step budget and the screen-space shadow march.
- **`EFX_AO_TargetFrameTimeMs`** *(float/slider)* — **Target Frame Time (Ms)**: Frame budget at which the frame-time guard starts reducing samples; requires a non-fixed policy.
- **`EFX_AO_MinimumBudgetRatio`** *(float/slider)* — **Minimum Sample Budget Ratio**: Lower bound on the sample budget under frame-time pressure (0.25–1.0).

### Blending
- **`EFX_AO_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, uses this effect's own Blend/Opacity instead of the framework globals.
- **`EFX_AO_Blend`** *(int/combo)* — **Blend Mode**: Composite method for the AO layer (Normal through Hard Mix, incl. W3C non-separable Hue/Saturation/Color/Luminosity).
- **`EFX_AO_Opacity`** *(float/slider)* — **Opacity**: Final mix between the game image and the AO-shaded result.

### Film Grain

- **`EFX_AO_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_AO_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_AO_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_AO_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_AO_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_AO_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_AO_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_AO_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_AO_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, uses this effect's own Depth Buffer values instead of the framework globals.
- **`EFX_AO_DepthLayer`** *(int/combo)* — **Depth Range**: Limits where the effect renders (Full Screen / Foreground / Midground / Background / Midground+Background / Custom Range).
- **`EFX_AO_DepthNear`** *(float/slider)* — **Near Depth Layer**: Near culling point for Custom Range (0 = near plane).
- **`EFX_AO_DepthFar`** *(float/slider)* — **Far Depth Layer**: Far culling point for Custom Range (1 = far plane/sky).
- **`EFX_AO_DepthCull`** *(float/slider)* — **Culling Softness**: Width of the smooth transition at both culling points; 0 = hard step.

### Motion Vectors
- **`EFX_AO_OverrideMotion`** *(bool)* — **Override Motion Vectors**: When enabled, temporal accumulation additionally requires published vectors to meet this effect's own Motion Confidence Threshold.
- **`EFX_AO_MotionConfidence`** *(float/slider)* — **Motion Confidence Threshold**: Consumer-side acceptance threshold on published vectors' confidence; higher rejects uncertain reprojections harder.
- **`EFX_AO_HistoryWeight`** *(float/slider)* — **History Weight**: How much of the validated previous-frame occlusion all RT implementations carry forward (all route through the temporal chain now); 0 keeps only the current frame.
- **`EFX_AO_HistoryClamp`** *(int/combo)* — **History Clamp**: Store-time ghost clamp shape: Padded Range (classic [min,max] +25%) or Variance Moments (mean ± 1.25 std dev).
- **`EFX_AO_AdaptiveFeedback`** *(float/slider)* — **Adaptive Feedback**: Divergence-driven reduction of the history blend toward 80% of History Weight; 0 keeps fixed EMA.
- **`EFX_AO_MotionDecay`** *(float/slider)* — **Motion Decay**: Reprojections moving far across the frame (256px+) receive no history, cutting smear trails on fast pans.
- **`EFX_AO_CatmullRomHistory`** *(float/slider)* — **Catmull-Rom History**: Sharpened history resample (Laplacian sharpen on the 4-tap bilinear); 0 keeps bilinear (bit-identical).

### Debanding & Dithering
- **`EFX_AO_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses this effect's own Debanding & Dithering values instead of the framework globals.
- **`EFX_AO_DebandMode`** *(int/combo)* — **Debanding System**: Off / Standard (one pass) / Advanced (two passes, second at doubled radius).
- **`EFX_AO_DebandStrength`** *(float/slider)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull output toward the local average.
- **`EFX_AO_DebandThreshold`** *(float/slider)* — **Banding Detection Threshold**: LSB units of resolved output bit depth.
- **`EFX_AO_DebandSampling`** *(int/combo)* — **Sampling Quality**: Performance/Balanced (4 taps) / Quality/Ultra (8 taps); Global follows framework.
- **`EFX_AO_DitherMode`** *(int/combo)* — **Dithering System**: Off / Ordered (8×8 Bayer) / Blue Noise; both bounded to half an LSB.
- **`EFX_AO_DitherStrength`** *(float/slider)* — **Dithering Strength**: 1.0 = classic full-scale dither (±0.5 LSB).
- **`EFX_AO_OutputBitDepth`** *(int/combo)* — **Output Bit Depth**: Auto (runtime macros) / 6-bit / 8-bit / 10-bit / 16-bit.

### Debug
- **`EFX_AO_Debug`** *(int/combo)* — **Debug View**: 0–5 shared contract; 6 = applied occlusion (R) and shadow term (G) — the RG16F temporal handoff carries exactly these two diagnostic slots; 7 = indoor/outdoor classifier (green = enclosed, blue = open, over a dimmed source); 8–10 debanding/dithering diagnostics.

---

## EchelonFX_GlobalIllumination

*EchelonFX screen-space indirect-light approximation.*

Global Illumination exposes two implementation selectors. The deterministic selector in the primary group chooses the gather variant; the Ray Tracing selector (gated by *Enable Ray Tracing*) chooses the ray-marched indirect estimator.

**Deterministic Implementation selector** — `EFX_SSGI_Implementation` — *Implementation* (6 variants):
0. Fast Neighborhood — base ring, soft rejection, achromatic.
1. Depth-Weighted Gather — +1.75× ring, sharp rejection.
2. Diffuse Color Bleed — neighbor-chroma tint with a 1.15× wider gather reach.
3. Edge-Aware Clamped Gather — +luminance-edge weighting + 1.25×-neighbor clamp.
4. Multi-Scale Edge-Aware Indirect — three radial bands 0.75×/1.65×/2.5×.
5. Light-Source Emitter Gather — the emitter-gather SSGI lineage; neighbors above Emitter Threshold radiate absolute radiance.

**Ray Tracing Implementation selector** — `EFX_SSGI_RTImplementation` — *Implementation* (4 RT estimators):
0. Diffuse Rays — each validated hit contributes the hit pixel's radiance with a distance falloff.
1. Diffuse Rays + Hit Bounce — additionally gathers a small 4-tap brightness-weighted absolute-radiance neighborhood around each hit and adds half of its mean as an approximate second transport bounce (bounded, quality-independent).
2. Temporal Diffuse Rays — runs the Diffuse Rays estimator and accumulates it over frames through the shared motion-vector provider of the Framework; the stochastic noise resolves over frames instead of standing still.
3. Glossy VNDF Rays — (the variance-moments GI lineage) samples the reflected half vector from the GGX visible-normal distribution (Heitz 2018, the shared EFX_RT_VNDFNormal), so the glossy indirect lobe keeps its grazing-angle energy where a cosine hemisphere would wash it out.

### Global Illumination
- **`EFX_SSGI_Implementation`** *(int/combo)* — **Implementation**: Gather variant (see the deterministic list above).
- **`EFX_SSGI_Quality`** *(int/combo)* — **Quality**: Gather taps before adaptive reduction: 4/6/8/12 at Performance through Ultra; ray-traced estimator scales 1–4 rays and 8–16 steps.
- **`EFX_SSGI_Strength`** *(float/slider)* — **Strength**: Blend strength of the indirect lighting layer (composite opacity multiplier); 0 renders the effect neutral. Composes with Opacity (effective opacity = Opacity × Strength) and Intensity (radiance brightness). Default 1.0 (bit-identical).
- **`EFX_SSGI_Intensity`** *(float/slider)* — **Intensity**: Multiplier on accumulated indirect radiance; 0 renders the effect neutral in every blend mode.
- **`EFX_SSGI_Radius`** *(float/slider)* — **Gather Radius**: Gather radius in normalized screen units; ray-traced estimator converts this footprint to a view-space ray reach.
- **`EFX_SSGI_AlbedoExtraction`** *(float/slider)* — **Albedo Extraction**: Albedo-modulated GI (the albedo-modulation lineage); 0 keeps full GI everywhere (bit-identical), 1 applies full albedo-confidence modulation. The five-tap confidence fetch runs only inside the live region (bit-identical: the stored payload is exactly zero outside it).
- **`EFX_SSGI_VegetationProtection`** *(float/slider)* — **Vegetation Protection**: Depth-noise gate detects foliage/alpha-tested surfaces and suppresses GI there; uses only ddx/ddy of depth.
- **`EFX_SSGI_ColorBleed`** *(float/slider)* — **Color Bleed**: How much neighbor chroma tints the indirect light (saturation control); 0 = achromatic.
- **`EFX_SSGI_DepthFalloff`** *(float/slider)* — **Depth Falloff**: Relative depth-rejection rate around each implementation's tuned base; higher tightens contact lighting.
- **`EFX_SSGI_DepthBias`** *(float/slider)* — **Depth Bias**: Depth tolerance subtracted from neighbor depth differences before the bilateral weight; neutral for the ray-traced estimator.
- **`EFX_SSGI_EdgeProtection`** *(float/slider)* — **Edge Protection**: Strength of luminance-edge weighting; applied to every implementation (the edge-aware variants at full strength, the others at half); 0 disables.
- **`EFX_SSGI_ContributionLimit`** *(float/slider)* — **Contribution Limit**: Opt-in firefly clamp bounding each sample's indirect radiance to this multiple of source luminance; 0 disables.
- **`EFX_SSGI_EmitterHeader`** *(int/radio)* — *(inert section label "Global Illumination: Light-Source Emitter Gather")*: the Emitter Threshold below applies to the Light-Source Emitter Gather implementation only.
- **`EFX_SSGI_EmitterThreshold`** *(float/slider)* — **Emitter Threshold**: Minimum neighbor luminance to act as a light emitter in Light-Source Emitter Gather; neutral for every other implementation.
- **`EFX_SSGI_BrightnessProtection`** *(float/slider)* — **Brightness Protection**: Prevents the GI from brightening already-bright areas; lit surfaces above ~50% luminance receive progressively less GI; 0 (default) applies the full GI (bit-identical).
- **`EFX_SSGI_HDRLightmap`** *(float/slider)* — **HDR Lightmap**: Tonemap-inverse lightmap recovering HDR-ish radiance from the display-encoded backbuffer before gathering, so bright sources contribute proportionally more; 0 (default) uses the raw backbuffer (bit-identical). Pair with Brightness Protection.
- **`EFX_SSGI_BrightnessAdaptive`** *(float/slider)* — **Brightness Adaptive**: Inverse-brightness sample scaling — darker receiver pixels get more gather samples (lowest SNR benefits most); 0 (default) = fixed count (bit-identical). No effect at the Performance tier (already at the 4-tap floor).

### Indirect Lighting
- **`EFX_SSGI_UseIndirectLighting`** *(bool)* — **Enable Screen-Space Indirect Lighting**: Toggle the SSIL sub-stage (the SSIL lineage): a depth-aware hemisphere ray march that estimates one-bounce indirect light from nearby surfaces and adds it to the indirect layer alongside the main SSGI. Each validated hit contributes its brightness-weighted radiance through a smoothstep distance attenuation (the lineage's `1 − smoothstep(0, 1, step/16)`) and a normal-agreement bilateral weight (`max(0, dot(receiverNormal, hitNormal))²` — reconstructed via the validated 5-tap `EFX_RT_NormalFromPositions`, gated at Balanced+ to keep the Performance tier at the contact-ray floor). Off by default.
- **`EFX_SSGI_IndirectIntensity`** *(float/slider)* — **Indirect Intensity**: Strength of the SSIL contribution; 1.0 = neutral, 0 = none.
- **`EFX_SSGI_IndirectRadius`** *(float/slider)* — **Indirect Radius**: Gather radius for the SSIL hemisphere march in normalized screen units.
- **`EFX_SSGI_IndirectColorBleed`** *(float/slider)* — **Color Bleeding**: How much neighboring surface color tints the bounced light; 0 = achromatic (white bounce), 1 = full color bleeding.
- **`EFX_SSGI_Spread`** *(float/slider)* — **Spread & Scattering**: Pushes GI into dark regions so light penetrates shadows and unlit corners. The boost is gated by receiver luminance (smoothstep 0.2→0.6) so only genuinely dark areas are lifted — midtones, highlights, light sources and already-lit surfaces are never overexposed. Composes with the Brightness Protection gate. 0 = bit-identical.
- **`EFX_SSGI_IndoorOutdoor`** *(float/slider)* — **Indoor/Outdoor Adaptation**: Depth-buffer classifier (shared `EFX_IndoorFactor` helper in `EchelonFX_RayTracing.fxh`, reuses the four cardinal axial depths every estimator already samples — zero extra fetches) that emphasizes ray-traced GI and the SSIL sub-stage in enclosed spaces and restricts them in open areas where rays escape to sky and produce streak/band artifacts across vast depth ranges. Also adapts the Depth Bias (extra outdoor tolerance) and Depth Falloff (tighter indoors ×1.4, looser outdoors ×0.6). 0 = disabled (bit-identical); 0.5 = reference strength; 1.0 = maximum indoor emphasis / outdoor restriction.

### Ray Tracing
- **`EFX_SSGI_RTEnable`** *(bool)* — **Enable Ray Tracing**: Replaces the deterministic gather with the shared ray-traced estimator: quality-scaled stochastic rays marched through the depth buffer.
- **`EFX_SSGI_RTImplementation`** *(int/combo)* — **Implementation**: The ray-traced indirect estimator (see the RT list above).
- **`EFX_SSGI_RTFov`** *(float/slider)* — **Camera Field Of View**: Approximate vertical FoV (aspect-corrected) used to reconstruct view-space positions, the surface normal and the ray lobe; consumed by every GI estimator (the RT march, the gather's normal/hemisphere projection and the SSIL sub-stage).
- **`EFX_SSGI_RTRayLength`** *(float/slider)* — **Ray Length**: Multiplier on the ray-traced estimator's reach, as multiples of the Radius footprint converted to view units.
- **`EFX_SSGI_RTTemporalJitter`** *(bool)* — **Temporal Jitter**: Off = frame-stable fixed dither; On = golden-ratio phase decorrelates every frame (recommended for Temporal Diffuse Rays and Glossy VNDF Rays).
- **`EFX_SSGI_RTRoughness`** *(float/slider)* — **Glossy Roughness**: Perceptual roughness of the glossy indirect lobe the Glossy VNDF Rays implementation traces; 0.05 = near-mirror, 1.0 = whole hemisphere.
- **`EFX_SSGI_JitterPattern`** *(int/combo)* — **Jitter Pattern**: the stochastic per-pixel phase source - the validated interleaved-gradient hash (default) or the framework's shared blue-noise tile (faster temporal convergence). Default Interleaved Gradient (bit-identical).
- **`EFX_SSGI_BentNormalGuidance`** *(float/slider)* — **Bent Normal Guidance**: recenters the diffuse hemisphere on the shared bent-normal bus (the AO effect's GTAO bent normals), agreement-scaled so the hemisphere never reorients below its own surface. Default 0 (bit-identical).
- **`EFX_SSGI_CrossEffectBounce`** *(float/slider)* — **Cross-Effect Bounce**: extends Multi-Bounce with the shared reflection-radiance bus (the Reflections effect's accumulated history at each hit pixel). Default 0 (bit-identical).
- **`EFX_SSGI_RTSpatialFilter`** *(float/slider)* — **Spatial Filter**: Strength of the depth-aware bilateral spatial filter applied to the temporally-resolved payload in the composite stage; 0 (default) = unfiltered, 1 = full smoothing, silhouette edges preserved.
- **`EFX_SSGI_OklabDistance`** *(float/slider)* — **Oklab Distance Attenuation**: Replaces the linear RGB hit-distance falloff with an Oklab lightness-channel division that darkens distant hits in line with human brightness perception; 0 (default) = linear RGB falloff (bit-identical). Applies to the ray-traced estimator's hit radiance.
- **`EFX_SSGI_SkyColor`** *(color)* — **Sky Ambient Color**: Sky-ambient fill color for sky-escape rays (scaled by the cosine falloff and march distance); black (default) produces zero contribution (bit-identical to the former sky-exclusion behavior).
- **`EFX_SSGI_MultiBounce`** *(float/slider)* — **Multi-Bounce**: Multi-bounce indirect lighting via history feedback — the hit color is brightened by the GI accumulated at the hit pixel in previous frames; 0 (default) = single-bounce (bit-identical). Requires ray tracing.

### Adaptive Sampling
- **`EFX_SSGI_SamplingPolicy`** *(int/combo)* — **Sampling Policy**: Opt-in adaptive gather budget scaling gather taps and the estimator's step budget (ray count follows Quality); Fixed Quality / Depth-Edge Adaptive / Frame-Time Guard / Hybrid Adaptive.
- **`EFX_SSGI_TargetFrameTimeMs`** *(float/slider)* — **Target Frame Time (Ms)**: Frame budget at which the frame-time guard starts reducing samples.
- **`EFX_SSGI_MinimumBudgetRatio`** *(float/slider)* — **Minimum Sample Budget Ratio**: Lower bound on the gather budget under frame-time pressure (0.25–1.0).
- **`EFX_SSGI_DepthRejectThreshold`** *(float/slider)* — **Skip Low Depth-Weight Color Taps**: Skips the color lookup when the depth bilateral weight is negligible; 0 disables early rejection. With Override Adaptive Sampling off the framework's global Skip Low Depth-Weight Color threshold applies; with it on this local slider applies.

### Blending
- **`EFX_SSGI_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, uses this effect's own Blend/Opacity instead of the framework globals.
- **`EFX_SSGI_Blend`** *(int/combo)* — **Blend Mode**: Composite method for the indirect layer (Normal through Hard Mix, incl. W3C non-separable modes).
- **`EFX_SSGI_Opacity`** *(float/slider)* — **Opacity**: Final mix between the game image and the indirect-lit result.

### Film Grain

- **`EFX_SSGI_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_SSGI_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_SSGI_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_SSGI_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_SSGI_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_SSGI_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_SSGI_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_SSGI_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_SSGI_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, uses this effect's own Depth Buffer values instead of the framework globals.
- **`EFX_SSGI_DepthLayer`** *(int/combo)* — **Depth Range**: Limits where the effect renders (Full Screen / Foreground / Midground / Background / Midground+Background / Custom Range).
- **`EFX_SSGI_DepthNear`** *(float/slider)* — **Near Depth Layer**: Near culling point for Custom Range (0 = near plane).
- **`EFX_SSGI_DepthFar`** *(float/slider)* — **Far Depth Layer**: Far culling point for Custom Range (1 = far plane/sky).
- **`EFX_SSGI_DepthCull`** *(float/slider)* — **Culling Softness**: Width of the smooth transition at both culling points; 0 = hard step.

### Motion Vectors
- **`EFX_SSGI_OverrideMotion`** *(bool)* — **Override Motion Vectors**: When enabled, temporal accumulation additionally requires published vectors to meet this effect's own Motion Confidence Threshold.
- **`EFX_SSGI_MotionConfidence`** *(float/slider)* — **Motion Confidence Threshold**: Consumer-side acceptance threshold on published vectors' confidence; higher rejects uncertain reprojections harder.
- **`EFX_SSGI_HistoryWeight`** *(float/slider)* — **History Weight**: How much validated previous-frame estimate the temporal implementations (Temporal Diffuse Rays and Glossy VNDF Rays) carry forward; trails changing light ~1/(1−weight) frames.
- **`EFX_SSGI_HistoryClamp`** *(int/combo)* — **History Clamp**: Store-time ghost clamp shape: Padded Range ([min,max]+25%) or Variance Moments (mean ± 1.25 std dev).
- **`EFX_SSGI_AdaptiveFeedback`** *(float/slider)* — **Adaptive Feedback**: Divergence-driven reduction of the history blend toward 80% of History Weight; 0 keeps fixed EMA.
- **`EFX_SSGI_MotionDecay`** *(float/slider)* — **Motion Decay**: Reprojections moving far across the frame (256px+) receive no history, cutting smear trails on fast pans.
- **`EFX_SSGI_OklabTemporal`** *(float/slider)* — **Oklab Temporal Blend**: Interpolates current-frame estimate with reprojected history in Oklab perceptual space (eliminates hue-popping); 0 keeps linear lerp.
- **`EFX_SSGI_CatmullRomHistory`** *(float/slider)* — **Catmull-Rom History**: Sharpened history resample (Laplacian on the 4-tap bilinear); 0 keeps bilinear (bit-identical).

### Debanding & Dithering
- **`EFX_SSGI_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses this effect's own Debanding & Dithering values instead of the framework globals.
- **`EFX_SSGI_DebandMode`** *(int/combo)* — **Debanding System**: Off / Standard (one pass) / Advanced (two passes, second at doubled radius).
- **`EFX_SSGI_DebandStrength`** *(float/slider)* — **Debanding Strength**: How far threshold-accepted neighborhood evidence may pull output toward the local average.
- **`EFX_SSGI_DebandThreshold`** *(float/slider)* — **Banding Detection Threshold**: LSB units of resolved output bit depth.
- **`EFX_SSGI_DebandSampling`** *(int/combo)* — **Sampling Quality**: Performance/Balanced (4 taps) / Quality/Ultra (8 taps); Global follows framework.
- **`EFX_SSGI_DitherMode`** *(int/combo)* — **Dithering System**: Off / Ordered (8×8 Bayer) / Blue Noise; both bounded to half an LSB.
- **`EFX_SSGI_DitherStrength`** *(float/slider)* — **Dithering Strength**: 1.0 = classic full-scale dither (±0.5 LSB).
- **`EFX_SSGI_OutputBitDepth`** *(int/combo)* — **Output Bit Depth**: Auto (runtime macros) / 6-bit / 8-bit / 10-bit / 16-bit.

### Debug
- **`EFX_SSGI_Debug`** *(int/combo)* — **Debug View**: 0–5 shared contract; 6 = active estimator intermediates (R = indirect radiance; G/B = history support and History Weight-scaled support under the temporal implementations, ray hit fraction and mean hit distance under non-temporal ray tracing, mean depth and edge weights under the gather); 7 = indoor/outdoor classifier (green = enclosed, blue = open, over a dimmed source); 8–10 debanding/dithering diagnostics.

---

## EchelonFX_VirtualLights

*EchelonFX | Virtual Lights — three independent virtual light sources positioned in 3D view space, each with dedicated controls for position, color, intensity, bloom, softness, luminescence and depth-based raytraced occlusion; the lights react dynamically to the scene's ambient brightness (modeled after the Ambient Dirt system in EchelonFX_AdaptiveLens.fx) and the chromatic fringe is integrated into the Chromatic Aberration framework. Positions are specified in normalized view-space coordinates (X/Y NDC-like, Z normalized depth) and converted internally to true view space via the Camera FOV tangent pair. Ships `enabled = false`.*

### Virtual Lights
The primary group: the master toggle and the quality ladder first, then the two shared scene responses every volumetric lighting effect carries in the same primary-group position (Atmospheric Perspective and Scene Luminance Adaptation). The former shared "Virtual Lights: Scene Response" and "Virtual Lights: Atmosphere" radio header sections were dissolved into the per-light Lighting / Color configurations — each virtual light manages its own scene response and atmosphere.
- **`EFX_VL_Enable`** *(bool)* — **Enable Virtual Lights**: Master toggle for the effect — when off, the effect is fully bypassed (no light contribution, no CA fringe, no anchor integration, zero cost). Off by default.
- **`EFX_VL_Quality`** *(int/combo)* — **Quality**: Computational fidelity of the per-light occlusion march and the atmospheric gather — Performance = 4 depth probes per light, Balanced = 6, Quality = 8, Ultra = 12; the march budget scales further through the Adaptive Sampling policy; Global follows the shared quality level of the `EchelonFX | Framework` effect. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_VL_AtmosphericPerspective`** *(float/slider)* — **Atmospheric Perspective**: Depth-shaped scattering response (the shared Volumetric Fog / Dust principles) — each light's luminous glow builds toward the far end of its own depth span (the aerial-perspective law; the light's Position Z depth plane is the span anchor), so a light near the camera plane keeps a subdued halo while a deep light carries the full glow. 0 (the default, bit-identical) keeps every light's scattering response depth-uniform. Range 0–1.
- **`EFX_VL_SceneLuminanceAdaptation`** *(float/slider)* — **Scene Luminance Adaptation**: How strongly the lights adapt to the scene's tone-mapped brightness (the shared `EFX_VCore_SceneLumaAdapt` core both Volumetric Fog and Dust elements consume) — dark scenes carry dimmer virtual lights, bright scenes brighter; applied once to the accumulated light field of all three lights after every per-light response and per-light atmospheric coloring. 0 (the default, bit-identical) disables the adaptation. Range 0–1.

### Virtual Light 1 / Virtual Light 2 / Virtual Light 3
One complete parent group per light slot: the `Enable Virtual Light N` toggle opens the group, then the Positioning, Lighting, Color and Animation sections follow as radio header subgroups inside the group. The three lights share the identical implementation and control set.
- **`EFX_VL_Light1Enable` / `EFX_VL_Light2Enable` / `EFX_VL_Light3Enable`** *(bool)* — **Enable Virtual Light N**: The first setting of its group — toggles that light slot on or off; when off, the light's positioning, animation, illumination and occlusion march are all bypassed for the slot (no shader cost beyond the enable check) and its world-anchor accumulator snaps to zero. Off by default for all three.

#### Virtual Light N: Positioning (radio header section inside each light group)
`EFX_VL_Light1PositioningHeader` / `EFX_VL_Light2PositioningHeader` / `EFX_VL_Light3PositioningHeader` are the inert section labels.
- **`EFX_VL_Light1Space` / `EFX_VL_Light2Space` / `EFX_VL_Light3Space`** *(int/combo)* — **Position Space**: The coordinate space of the light's Position — View Space (Camera-Relative): X/Y are NDC-like in the aspect-corrected view frustum and Z the normalized depth plane, so the light moves with the camera; World Space (Motion-Anchored): the light's screen anchor integrates the shared motion-vector provider's camera-motion field each frame (scaled by Camera Movement Response below), so the light stays anchored to the world while the camera pans, persisted in a 3×1 anchor texture (one texel per light); Screen Space (Display-Fixed): X/Y map directly onto the display (Y spans the full height TOP TO BOTTOM — the +1 edge is the BOTTOM of the screen) and the light never reacts to camera movement; Z still selects the depth plane for the occlusion march.
- **`EFX_VL_Light1Position` / `EFX_VL_Light2Position` / `EFX_VL_Light3Position`** *(float3/slider)* — **Position**: The light's base position as X/Y/Z coordinates — X/Y are NDC-like (−1 = left/bottom, +1 = right/top in View/World Space; direct display mapping in Screen Space) and Z is the normalized depth plane (0 = at camera, 1 = far plane) in every space; animation and the world-anchor integration offset this base position at render time. Range −1–1 per component, step 0.01.
- **`EFX_VL_Light1Scale` / `EFX_VL_Light2Scale` / `EFX_VL_Light3Scale`** *(float/slider)* — **Scale**: Global spatial multiplier on the light's footprint — scales the Light Size core radius, the Bloom halo radius and the falloff reach together; 1.0 keeps the calibrated sizes. Range 0.25–4.
- **`EFX_VL_Light1CameraResponse` / `EFX_VL_Light2CameraResponse` / `EFX_VL_Light3CameraResponse`** *(float/slider)* — **Camera Movement Response**: How strongly the world-space anchor compensates the published camera-motion field — only active while Position Space is World Space (Motion-Anchored); 1.0 fully counter-shifts the anchor each frame so the light holds its world position, 0 collapses to the view-space behavior; while the shared motion-vector provider is not publishing, the anchor freezes instead of drifting. Range 0–1.

#### Virtual Light N: Lighting (radio header section inside each light group)
`EFX_VL_Light1LightHeader` / `EFX_VL_Light2LightHeader` / `EFX_VL_Light3LightHeader` are the inert section labels. The section opens with this light's own scene-response controls (the dissolved shared "Virtual Lights: Scene Response" section dissolved, sourced from the shared `EFX_VCore_` cores like the Volumetric Fog / Dust lighting chains), followed by the Highlights controls.
- **`EFX_VL_Light1Intensity` / `EFX_VL_Light2Intensity` / `EFX_VL_Light3Intensity`** *(float/slider)* — **Intensity**: The light's brightness multiplier on its emitted color, core and bloom contribution — 0 bypasses the light entirely, 1 emits at its base Color, above 1 amplifies toward the Bloom halo. Range 0–4.
- **`EFX_VL_Light1Size` / `EFX_VL_Light2Size` / `EFX_VL_Light3Size`** *(float/slider)* — **Light Size**: The light's core radius (the tight disc around the source point), in fractions of the screen's larger dimension and scaled by the Positioning Scale — 0 keeps the default rendering (the glow is the pure Bloom halo). Range 0–0.5.
- **`EFX_VL_Light1Softness` / `EFX_VL_Light2Softness` / `EFX_VL_Light3Softness`** *(float/slider)* — **Softness**: The light's edge softness (penumbra) — 0 hard edge, 1 fully soft gradient; controls the smoothstep transition at the glow's boundary (core disc and bloom falloff alike). Range 0–1.
- **`EFX_VL_Light1Luminescence` / `EFX_VL_Light2Luminescence` / `EFX_VL_Light3Luminescence`** *(float/slider)* — **Luminescence**: How much the light responds to scene brightness (the Ambient Dirt-style reactivity) — the light's contribution is boosted where the scene is bright, driven past this light's own Brightness Threshold below. Range 0–1.
- **`EFX_VL_Light1Attenuation` / `EFX_VL_Light2Attenuation` / `EFX_VL_Light3Attenuation`** *(float/slider)* — **Distance Attenuation**: The inverse falloff of the light over its view-space distance to the shading pixel — the contribution divides by (1 + distance × Attenuation); 0 disables the falloff (the legacy uniform-glow behavior). Range 0–8.
- **`EFX_VL_Light1Scattering` / `EFX_VL_Light2Scattering` / `EFX_VL_Light3Scattering`** *(float/slider)* — **Scattering Intensity**: THIS light's in-scattered glow intensity — how brightly the wide Bloom halo radiates (light scattered into the air around the source); 1.0 keeps the calibrated halo strength bit-identically, 0 collapses the halo (only the Light Size core remains), above 1 exaggerates the atmospheric spread; also scales the Volumetric Raymarching implementation's collected scene light for this light — the bloom halo's energy is the product of this slider and the Glow Intensity control. Range 0–4.
- **`EFX_VL_Light1Glow` / `EFX_VL_Light2Glow` / `EFX_VL_Light3Glow`** *(float/slider)* — **Glow Intensity**: THIS light's independent GLOW control — the energy multiplier on the bloom halo, decoupled from the volumetric in-scatter that Scattering Intensity also drives (the halo's energy is the product of the two; the atmospheric medium must exist for the halo to exist). 1.0 (the default) keeps the calibrated halo bit-identically, 0 removes the direct bloom read while keeping the core and the raymarched in-scatter, 2 doubles the halo against an unchanged in-scatter. Range 0–2.
- **`EFX_VL_Light1BrightnessThreshold` / `EFX_VL_Light2BrightnessThreshold` / `EFX_VL_Light3BrightnessThreshold`** *(float/slider)* — **Brightness Threshold**: THIS light's scene luminance threshold above which its luminescence response activates, resolved through the shared `EFX_VCore_BrightnessGate` core. Range 0–2, default 0.65.
- **`EFX_VL_Light1LuminanceResponse` / `EFX_VL_Light2LuminanceResponse` / `EFX_VL_Light3LuminanceResponse`** *(float/slider)* — **Luminance Response**: The multiplier on THIS light's scene-brightness-driven illumination boost — 0 independent of scene brightness, 1.0 the full Ambient Dirt-style boost, above amplified. Range 0–3.
- **`EFX_VL_Light1AmbientResponse` / `EFX_VL_Light2AmbientResponse` / `EFX_VL_Light3AmbientResponse`** *(float/slider)* — **Ambient Response**: How much the scene's overall ambient brightness lifts THIS light's baseline intensity — up to double intensity in the brightest scene regions at 1.0 (the Ambient Dirt field); distinct from the light's Luminescence slider. Range 0–1, default 0.3.
- **`EFX_VL_Light1Anisotropy` / `EFX_VL_Light2Anisotropy` / `EFX_VL_Light3Anisotropy`** *(float/slider)* — **Anisotropy**: THIS light's Henyey-Greenstein phase function asymmetry, routed through the suite's shared phase-response core — positive forward-scatters, negative back-scatters, 0 isotropic. Range −0.85–0.85.
- **`EFX_VL_Light1DepthPerception` / `EFX_VL_Light2DepthPerception` / `EFX_VL_Light3DepthPerception`** *(float/slider)* — **Depth Perception**: THIS light's depth-band attenuation (the Volumetric depth-perception principle) — the contribution fades across pixels whose depth leaves the light's own Z plane; 0 disables the band, 1.0 applies the full attenuation across the documented 0.25 normalized-depth span. Range 0–1.
- **`EFX_VL_Light1Highlights` / `EFX_VL_Light2Highlights` / `EFX_VL_Light3Highlights`** *(float/slider)* — **Highlights**: Creates highlights on objects blocking THIS light's rays (the streaks that wrap around an occluder's silhouette), boosting the light's own resolved field at depth-discontinuity edges — independent of Intensity, gated by the light's resolved luminance response (the scene-luminescence linkage; the shared `EFX_Highlight_` core the Adaptive Lens Shaft Highlights consume). Range 0–1.
- **`EFX_VL_Light1HighlightSpread` / `EFX_VL_Light2HighlightSpread` / `EFX_VL_Light3HighlightSpread`** *(float/slider)* — **Highlight Spread**: Widens this light's highlight edge-detection kernel, extending the highlight radius around the occluder's silhouette. Range 0–1.
- **`EFX_VL_Light1HighlightThickness` / `EFX_VL_Light2HighlightThickness` / `EFX_VL_Light3HighlightThickness`** *(float/slider)* — **Highlight Thickness**: Dilates this light's highlight band outward from the occluder's silhouette (the sub-surface-scatter band width): a second, wider depth-edge cross is max'd into the detection, so the full-strength highlight extends up to 3x farther while the base cross keeps the crisp detection — independent of Spread (the detection reach) and Scattering (the ramp feather). 0 (the default) keeps the verbatim band (the dilation fetches never execute). Range 0–1.
- **`EFX_VL_Light1HighlightScattering` / `EFX_VL_Light2HighlightScattering` / `EFX_VL_Light3HighlightScattering`** *(float/slider)* — **Highlight Scattering**: Softens this light's highlight edges (an SSS-like diffusion), feathering the highlight into the surrounding glow. Range 0–1.
- **`EFX_VL_Light1HighlightOcclusion` / `EFX_VL_Light2HighlightOcclusion` / `EFX_VL_Light3HighlightOcclusion`** *(float/slider)* — **Highlight Occlusion**: Selects which side of the occluder's silhouette this light's highlight lands on — 0.5 (the default) the default both-sides band; 1.0 the occluder's own rim (the sub-surface-scatter / rim-light read, the light wrapping onto the object); 0.0 the background side (the bounced-light / light-wrap read), with continuous blends between. Range 0–1.
- **`EFX_VL_Light1HighlightGloss` / `EFX_VL_Light2HighlightGloss` / `EFX_VL_Light3HighlightGloss`** *(float/slider)* — **Highlight Gloss**: The energy concentration of this light's highlight — 0.5 (the default) the neutral linear concentration; 1.0 tight glossy specular beads at the strongest depth edges (a bounded exponent of 4); 0.0 a broad diffuse bounce wash (an exponent of 0.25). Combine with Occlusion 1.0 for the glossy specular rim, or Occlusion 0.0 + Gloss 0 for the broad bounced-light wash. Range 0–1.
- **`EFX_VL_Light1HighlightBloom` / `EFX_VL_Light2HighlightBloom` / `EFX_VL_Light3HighlightBloom`** *(float/slider)* — **Highlight Bloom**: THIS light's highlight BLOOM lobe — a wide, soft secondary glow around the main highlight band (bounced surface lighting): a far-ring depth probe (up to 5x the detection radius) shaped into a heavily feathered band at half the main band's energy ceiling, on the same silhouette side as the Highlight Occlusion selection and with the same Depth Bias / Falloff suppression. 0 (the default) no bloom lobe. Same kernel law as the Adaptive Lens Shaft Highlight Bloom. Range 0–1.
- **`EFX_VL_Light1HighlightBlur` / `EFX_VL_Light2HighlightBlur` / `EFX_VL_Light3HighlightBlur`** *(float/slider)* — **Highlight Blur**: THIS light's highlight BLUR — the main band's spatial softening through a diagonal ring averaged with the axial edge response (the 8-neighbor isotropic mean): the peak softens and the extent widens (the sub-surface diffusion read). Different from Highlight Scattering (the intensity ramp feather) and Highlight Thickness (the full-strength dilation). 0 (the default) keeps the crisp axial detection. Same kernel law as the Adaptive Lens Shaft Highlight Blur. Range 0–1.
- **`EFX_VL_Light1HighlightDepthBias` / `EFX_VL_Light2HighlightDepthBias` / `EFX_VL_Light3HighlightDepthBias`** *(float/slider)* — **Highlight Depth Bias**: The depth where this light's highlight suppression begins (normalized linearized depth). Range 0–1.
- **`EFX_VL_Light1HighlightFalloff` / `EFX_VL_Light2HighlightFalloff` / `EFX_VL_Light3HighlightFalloff`** *(float/slider)* — **Highlight Depth Falloff**: The span of this light's highlight fade, measured from the Highlight Depth Bias. Range 0–2, default 1.0.

#### Virtual Light N: Color (radio header section inside each light group)
`EFX_VL_Light1ColorHeader` / `EFX_VL_Light2ColorHeader` / `EFX_VL_Light3ColorHeader` are the inert section labels. The section closes with this light's own atmospheric coloring controls (the dissolved shared "Virtual Lights: Atmosphere" section dissolved, sourced from the shared `EFX_VCore_` color cores like the Volumetric Fog / Dust color chains).
- **`EFX_VL_Light1ColorPreset` / `EFX_VL_Light2ColorPreset` / `EFX_VL_Light3ColorPreset`** *(int/combo)* — **Color Preset**: This light's emission palette, resolved through the centralized EchelonFX preset table — Natural / Chroma / Source / Warm / Cold / Custom (Natural default: each light's own tailored color — light 1 the warm sunlight glow, light 2 the cool moonlight glow, light 3 the neon accent pink; Chroma couples the emission to the pixel's own light-source chromaticity through the local `EFX_VCore_LocalChroma` estimate (no neighborhood fetch); Source applies the pixel's source scene color; Warm/Cold the shared suite-wide palette; Custom this light's Color below).
- **`EFX_VL_Light1Color` / `EFX_VL_Light2Color` / `EFX_VL_Light3Color`** *(float3/color)* — **Color**: The light's emitted color tint in linear RGB (0–1 per channel), multiplied with Intensity and the glow falloff — used when this light's Color Preset is Custom; each default matches its light's Natural preset (warm (1.0, 0.85, 0.6) sunlight-style, cool (0.6, 0.8, 1.0) moonlight-style, saturated (1.0, 0.6, 0.8) neon-style).
- **`EFX_VL_Light1ColorAdaptation` / `EFX_VL_Light2ColorAdaptation` / `EFX_VL_Light3ColorAdaptation`** *(float/slider)* — **Color Adaptation**: THIS light's chroma adaptation — progressively couples the emission toward the scene's dominant light-source chromaticity (the shared `EFX_VCore_DominantChroma` ring, fetched once per pixel while any light's adaptation is above 0), keeping the emission's own luminance; works on top of any Color Preset. 0 (the default) keeps the resolved emission. Range 0–1.
- **`EFX_VL_Light1Bloom` / `EFX_VL_Light2Bloom` / `EFX_VL_Light3Bloom`** *(float/slider)* — **Bloom Radius**: The light's bloom halo radius (the spatial extent of the wide scattered glow), in fractions of the screen's larger dimension and scaled by the Positioning Scale — the halo's ENERGY is the product of Scattering Intensity and Glow Intensity (its spatial extent is this radius alone) — 0 a point light, 0.15 a moderate halo, 0.5 a wide diffuse glow. Range 0–0.5.
- **`EFX_VL_Light1CAVisibility` / `EFX_VL_Light2CAVisibility` / `EFX_VL_Light3CAVisibility`** *(float/slider)* — **CA Visibility**: THIS light's ADDITIVE chromatic-aberration enhancement (the suite's per-feature CA Visibility architecture) — at 0 (the default) this light contributes no CA enhancement of its own while the centralized Chromatic Aberration group's base fringe still applies unchanged; above 0 an additive copy of the same centralized fringe lands only where this light actually contributes. Range 0–1.
- **`EFX_VL_Light1ColorScattering` / `EFX_VL_Light2ColorScattering` / `EFX_VL_Light3ColorScattering`** *(float/slider)* — **Color Scattering**: THIS light's luminance-preserving scattering tint (the shared `EFX_VCore_ScatteringTint` core) — drives the light's emitted field brightness with the local scene luminance while keeping its chroma offsets; 0 keeps the pure emitted color, 0.5 the suite's balanced tint. Range 0–1, default 0.5.
- **`EFX_VL_Light1AmbientColorResponse` / `EFX_VL_Light2AmbientColorResponse` / `EFX_VL_Light3AmbientColorResponse`** *(float/slider)* — **Ambient Color Response**: Blends THIS light's emitted field toward a bounded wide-radius ambient estimate of the environment (the shared `EFX_VCore_AmbientColor` ring — a fixed-radius 9-tap pixel-isotropic ring, fetched once per frame-pixel for all three lights while any light carries a response); 0 keeps the pure emitted color. Range 0–1.
- **`EFX_VL_Light1Saturation` / `EFX_VL_Light2Saturation` / `EFX_VL_Light3Saturation`** *(float/slider)* — **Saturation**: Chroma shaping of THIS light's emitted field — 1.0 exactly neutral, below desaturates toward luma (cinematic aerial perspective), above exaggerates chroma; brightness stays constant. Range 0–2.
- **`EFX_VL_Light1SurfaceResponse` / `EFX_VL_Light2SurfaceResponse` / `EFX_VL_Light3SurfaceResponse`** *(float/slider)* — **Surface Response**: THIS light's surface interaction — re-weights the emission by the reflectance of the surface it lands on (the pixel's own scene color normalized by its brightest channel, through the shared `EFX_VCore_SurfaceTint` law), so the light illuminates the scene's own palette instead of painting over it; energy-never-increasing, and genuinely black surfaces keep the emission unchanged. Applied as the final stage of the light's color chain. 0 (the default) keeps the pure additive glow. Range 0–1.

#### Virtual Light N: Animation (radio header section inside each light group)
`EFX_VL_Light1AnimHeader` / `EFX_VL_Light2AnimHeader` / `EFX_VL_Light3AnimHeader` are the inert section labels.
- **`EFX_VL_Light1AnimMode` / `EFX_VL_Light2AnimMode` / `EFX_VL_Light3AnimMode`** *(int/combo)* — **Animation**: Automated movement mode — Static (no movement) / Orbit (a circular sweep around the base position) / Drift (a smooth sinusoidal Lissajous path) / Pulse (intensity pulses, no position change) / the three Drift combinations layer this light's own Turbulence and Gust envelopes below (the Volumetric Dust motion taxonomy). Items: Static / Orbit / Drift / Pulse / Drift + Turbulence / Drift + Gusts / Drift + Turbulence + Gusts.
- **`EFX_VL_Light1AnimSpeed` / `EFX_VL_Light2AnimSpeed` / `EFX_VL_Light3AnimSpeed`** *(float/slider)* — **Anim Speed**: The animation speed multiplier for the selected movement mode (and this light's turbulence/gust envelopes). Range 0–2.
- **`EFX_VL_Light1AnimStrength` / `EFX_VL_Light2AnimStrength` / `EFX_VL_Light3AnimStrength`** *(float/slider)* — **Motion Strength**: Scales the amplitude of the selected movement mode (orbit radius, drift reach, turbulence displacement and Pulse intensity modulation alike); 0 collapses the movement and the pulse to a static, constant-intensity anchor. Range 0–1.
- **`EFX_VL_Light1Turbulence` / `EFX_VL_Light2Turbulence` / `EFX_VL_Light3Turbulence`** *(float/slider)* — **Turbulence**: THIS light's turbulence envelope (the Volumetric Dust motion taxonomy) — a value-noise flow field displaces the animated light path so the movement reads as organic air response; consumed by the light's Drift + Turbulence and Drift + Turbulence + Gusts modes, scaled by its Motion Strength. The former shared Air Motion group was dissolved into per-light controls. Range 0–1, default 0.35.
- **`EFX_VL_Light1Gusts` / `EFX_VL_Light2Gusts` / `EFX_VL_Light3Gusts`** *(float/slider)* — **Gusts**: THIS light's gust envelope (the Volumetric Dust motion taxonomy) — periodic wind surges lift the light's intensity and push its drift direction in believable pulses; consumed by the light's Drift + Gusts and Drift + Turbulence + Gusts modes, scaled by its Motion Strength. Range 0–1, default 0.3.

### Ray Tracing
- **`EFX_VL_OverrideRT`** *(bool)* — **Override Ray Tracing**: When enabled, this effect runs its own occlusion implementation (selected below) regardless of the global Enable Ray Tracing toggle in `EchelonFX | Framework` — the override IS the enable (there is no separate local Enable Ray Tracing toggle); while it is off, the shared Ray Length, Camera Field of View, Temporal Jitter and Jitter Pattern are inherited from the framework's Ray Tracing group. Off by default.
- **`EFX_VL_RTImplementation`** *(int/combo)* — **Implementation**: The per-light visibility estimator marched from the shading pixel toward each light's screen anchor — Binary Occlusion Rays: the deterministic default march (blockers snap fully lit/occluded; the stable low-noise default); Standard Ray Tracing (Light-Shaft Occlusion): the local linear march under the `EFX_RT_ShellBlocker` depth-shell contract (thin occluders shade partially, shallow grazers occlude weakly); Volumetric Raymarching: the shared volumetric march taxonomy (stride schedule, Beer-Lambert transmittance, shell-screened collection) — each unblocked probe also collects the in-scattered scene light along the path, scaled by Scattering Intensity. Items: Binary Occlusion Rays / Standard Ray Tracing (Light-Shaft Occlusion) / Volumetric Raymarching.
- **`EFX_VL_RTRayLength`** *(float/slider)* — **Ray Length**: The occlusion march reach toward each light, as a multiplier of the pixel-to-light distance — 1.0 marches the full path, above 1.0 the probes extend past the light so farther occluders are detected while each step becomes coarser. Range 0.25–4.
- **`EFX_VL_RTCameraFOV`** *(float/slider)* — **Camera Field of View**: The vertical field of view (in degrees) used to reconstruct view-space positions from the depth buffer — match the game's actual camera FOV for correct 3D light positioning; 75 is the balanced default. Range 30–120, step 1.
- **`EFX_VL_RTStepLength`** *(float/slider)* — **March Step Length**: Scales how the march distributes its probes over the ray length — below 1.0 concentrates the probes near the receiver, above 1.0 stretches them toward the light. Range 0.25–4.
- **`EFX_VL_RTOcclusionBias`** *(float/slider)* — **Occlusion Shell Thickness**: Occluder thickness of the shell-blocked implementations (Standard Ray Tracing and Volumetric Raymarching), in normalized view depth — thin occluders shade partially and shallow grazers occlude weakly instead of snapping; consumed by Volumetric Raymarching's Beer-Lambert optical depth as Occlusion Density's companion. Range 0–0.1, step 0.002, default 0.02.
- **`EFX_VL_RTOcclusionDensity`** *(float/slider)* — **Occlusion Density**: The Beer-Lambert optical depth of the Volumetric Raymarching glow's in-scatter collection; the two binary estimators are unaffected. Range 0–2.
- **`EFX_VL_RTTemporalJitter`** *(bool)* — **Temporal Jitter**: Decorrelates the march pattern frame-to-frame for temporal upscaling setups; off (the default) keeps the pattern frame-stable so single-frame noise does not shimmer.
- **`EFX_VL_RTJitterPattern`** *(int/combo)* — **Jitter Pattern**: The stochastic jitter source — Interleaved Gradient or Blue Noise (the shared 64×64 dither tile). Items: Interleaved Gradient / Blue Noise.

### Adaptive Sampling
- **`EFX_VL_OverrideAS`** *(bool)* — **Override Adaptive Sampling**: When enabled, this effect uses its own Sampling Policy selection below instead of the global setting published by the framework's Adaptive Sampling group; off, it follows the framework's global Enable Adaptive Sampling master switch (Fixed Quality while that switch is off). Off by default.
- **`EFX_VL_SamplingPolicy`** *(int/combo)* — **Sampling Policy**: The budget policy that scales the Ray Tracing path-march budget (the ray and step counts of every path-traced implementation) — Fixed Quality / Depth-Edge Adaptive / Frame-Time Guard / Hybrid Adaptive. Items: Fixed Quality / Depth/Edge Adaptive / Frame-Time Guard / Hybrid Adaptive.
- **`EFX_VL_TargetFrameTimeMs`** *(float/slider)* — **Target Frame Time (Ms)**: The frame-time budget the Frame-Time Guard and Hybrid Adaptive policies steer toward. Range 8–50.
- **`EFX_VL_MinimumBudgetRatio`** *(float/slider)* — **Minimum Sample Budget Ratio**: The floor the adaptive policies never reduce the march budget below, as a ratio of the Fixed Quality budget. Range 0.25–1.

### Blending
- **`EFX_VL_OverrideBlend`** *(bool)* — **Override Blending Mode**: When enabled, uses its own Blend Mode and Opacity; Blending is implicitly active for this effect regardless of the framework's Blending settings. Off by default.
- **`EFX_VL_Blend`** *(int/combo)* — **Blend Mode**: Composite method for the virtual lights layer (the shared 23-mode Normal–Hard Mix set; no blend mode generates additional luminous energy — the virtual lights layer is a depth-driven modulation of the existing frame).
- **`EFX_VL_Opacity`** *(float/slider)* — **Opacity**: Final mix between the game image and the composited virtual lights result. Range 0–1.

### Film Grain
- **`EFX_VL_OverrideGrain`** *(bool)* — **Override Film Grain**: When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass; off (default) inherits the framework's global Film Grain settings.
- **`EFX_VL_Grain`** *(int/combo)* — **Implementation**: LOCAL grain synthesis method, only active when Override Film Grain is enabled — the same shared `EFX_Grain_Apply` family the framework's Film Grain Implementation routes to. Items: None / Emulsion / Digital Sensor / Energy Conservative / Rotated Perlin / Gaussian Multiplicative / Density Perlin / Quantized Halide / Simplex Gradient.
- **`EFX_VL_GrainAmount`** *(float/slider)* — **Film Grain Amount**: LOCAL override of the framework's Film Grain Amount — strength of the grain (0 bypasses before any noise evaluation). Range 0–1.
- **`EFX_VL_GrainSize`** *(float/slider)* — **Film Grain Size**: LOCAL override of the framework's Film Grain Size — grain cell size in pixels. Range 0.25–4.
- **`EFX_VL_GrainAnchor`** *(float/slider)* — **Grain Anchor**: LOCAL override of the framework's Grain Anchor — the luminance the grain response is centered on. Range 0–1.
- **`EFX_VL_GrainShadowReach`** *(float/slider)* — **Grain Shadow Reach**: LOCAL override of the framework's Grain Shadow Reach — how far below the anchor the grain response fades out. Range 0–1.
- **`EFX_VL_GrainHighlightReach`** *(float/slider)* — **Grain Highlight Reach**: LOCAL override of the framework's Grain Highlight Reach — how far above the anchor the grain response fades out. Range 0–1.
- **`EFX_VL_GrainDecorrelation`** *(float/slider)* — **Grain Color Decorrelation**: LOCAL override of the framework's Grain Color Decorrelation — mix between monochrome grain and independent per-channel dye-layer grain. Range 0–1, step 0.05.

### Depth Buffer
- **`EFX_VL_OverrideDepth`** *(bool)* — **Override Depth Buffer**: When enabled, uses its own Depth Buffer settings; Depth is implicitly active for this effect regardless of the framework's Depth Detection toggle. Off by default.
- **`EFX_VL_DepthLayer`** *(int/combo)* — **Depth Range**: Limits where the virtual lights render, in ReShade normalized linearized depth — every virtual lights implementation fundamentally requires the depth buffer for its occlusion computation, so the depth fetch itself is not skipped in Full Screen (only the region gate's own sampling is). Items: Full Screen / Foreground / Midground / Background / Midground + Background / Custom Range.
- **`EFX_VL_DepthNear`** *(float/slider)* — **Near Depth Layer**: Near culling point for the Custom Range preset (0 = near plane); ignored by the other presets. Range 0–1.
- **`EFX_VL_DepthFar`** *(float/slider)* — **Far Depth Layer**: Far culling point for the Custom Range preset (1 = far plane / sky); ignored by the other presets. Range 0–1.
- **`EFX_VL_DepthCull`** *(float/slider)* — **Culling Softness**: Width of the smooth transition at both culling points; 0 produces a hard step. Range 0–0.25.

### Chromatic Aberration
- **`EFX_VL_OverrideCA`** *(bool)* — **Override Chromatic Aberration**: When enabled, uses its own Chromatic Aberration settings; CA is implicitly active for this effect (the local CA mode applies even if the framework's CA is None). Off by default.
- **`EFX_VL_CA`** *(int/combo)* — **Implementation**: Lens-fringe style applied to the composited result, active only inside this effect's affected region — the same shared `EFX_CA_Fringe` family the framework's Chromatic Aberration Implementation routes to. Items: None / RGB Shift / Radial Zoom / Spectral Dispersion / Spectral Fringe / Lens Profile.
- **`EFX_VL_CAStrength`** *(float/slider)* — **CA Strength**: Displacement magnitude of the selected chromatic-aberration style; 0 disables the fringing entirely. Range 0–1.
- **`EFX_VL_CASpread`** *(float/slider)* — **CA Spread**: Local override for the framework's CA Spread (the spatial spread of the chromatic-aberration fringe) — 1.0 keeps each style's calibrated displacement; applies only while Override Chromatic Aberration is enabled, otherwise the framework global on control texel 9 is inherited. Range 0–2.

### Debanding & Dithering
- **`EFX_VL_OverrideDD`** *(bool)* — **Override Debanding & Dithering**: When enabled, uses its own Debanding & Dithering settings, restricted to the areas or regions where the effect is active (the local strengths are scoped by the light presence factor); DD is implicitly active for this effect (the local modes apply even if the framework's modes are Off). Off by default.
- **`EFX_VL_DebandMode`** *(int/combo)* — **Debanding System**: Per-effect counterpart of the framework's debanding selector — virtual lights gradients are banding-prone, so the shared system applies here like on every integrating effect. Items: Off / Standard / Advanced.
- **`EFX_VL_DebandStrength`** *(float/slider)* — **Debanding Strength**: Per-effect counterpart of the framework's debanding strength slider. Range 0–1.
- **`EFX_VL_DebandThreshold`** *(float/slider)* — **Banding Detection Threshold**: In LSB units of the resolved output bit depth. Range 0–4.
- **`EFX_VL_DebandSampling`** *(int/combo)* — **Sampling Quality**: Per-effect debanding neighborhood footprint; Global follows the framework's Quality level. Items: Performance / Balanced / Quality / Ultra / Global.
- **`EFX_VL_DitherMode`** *(int/combo)* — **Dithering System**: Per-effect counterpart of the framework's dithering selector. Items: Off / Ordered / Blue Noise.
- **`EFX_VL_DitherStrength`** *(float/slider)* — **Dithering Strength**: 1.0 is the classic full-scale dither (±0.5 LSB of the resolved output bit depth). Range 0–1.
- **`EFX_VL_OutputBitDepth`** *(int/combo)* — **Output Bit Depth**: Per-effect output precision. Items: Auto / 6-bit / 8-bit / 10-bit / 16-bit.

### Debug
- **`EFX_VL_Debug`** *(int/combo)* — **Debug View**: Diagnostic views (13 entries); 0–5 shared contract, 6 Light Field (the virtual lights' raw illumination field, amplified for visibility, pre-blend), 7 CA Fringe (the chromatic aberration delta — the per-channel displacement applied this frame), 8 Brightness Gate (the scene-brightness response curve — the Ambient Dirt field), 9 Occlusion (the first enabled light's depth-occlusion march result — 1 fully visible, 0 fully occluded), 10–12 shared Debanding & Dithering diagnostics.

---

## EchelonFX_Reflections

*EchelonFX screen-space reflections. This is depth-guided screen-space ray marching, not hardware ray tracing.*

Complete rewrite hosting **six implementations** behind one shared settings contract, each adapting its reference march core into the EchelonFX pass convention (the Hi-Z Conservative core's RTF thickness/roughness prepass, then Estimate → Composite → Store) with the Framework's motion vectors replacing each reference's private flow/confidence textures and the shared `EFX_RT_TemporalHistory` replacing each reference's inline temporal blend. Full-resolution targets throughout (the prior half-res trace target was the prime suspect for the previous port's runtime defect and is removed). The Reflections group keeps the primary sequence Implementation → Quality → Strength → Intensity, with the general settings directly in the group and the implementation-specific machinery filed under the radio sub-category headers (Surface Detail, Trace March, Hit Response, Material Response, Advanced). The technique ships `enabled = false`.

**Implementation selector** — `EFX_SSR_Implementation` — *Implementation*:
0. **Stochastic SSR** — jittered view-space mirror march, two-band dynamic thickness, bisection refinement, distance + edge fade, F0 = 1.0 (mirror; used).
1. **Adaptive Thickness SSR** — adaptive thickness (grazing-compensated + ray-step + ray-depth), Surface Target gating, unclamped 4.0 reach span (the in-loop screen break is the only frustum bound), 2-iteration UV-space bisection, Stride-Jitter-routed K-space start phase, composite Schlick with F0 = 0.5 (the reference's shipped dielectric reflectance; used).
2. **Linear Trace SSR** — minimal linear mirror march (perspective-scaled, stride-consistent thickness band), first-hit-wins, no Fresnel (blends by the distance alpha; `coreOwnsFalloff`), Quality/Ultra tiers add a 4-iteration crossing bisection.
3. **Exponential Trace SSR** — exponential stride with the reference's Bayer term fused with the shared stratified phase, loop-reset refinement, the reference's graze fade `1 − NdotV` (the old sign-corrected form had deleted it) and its distance fade `saturate(1 − d/0.8)`, Schlick Fresnel (F0 = 0.04; used).
4. **Glossy Blend SSR** — the reference's mirror/hemisphere roughness blend restored verbatim: a three-channel decorrelated hemisphere draw (not a screen-plane ring), the un-renormalized lerped direction (shortened mid-blend strides are part of the methodology), an independent stride-noise channel, and the tier's own RayInc preset {2.0, 1.14, 1.045, 1.02} frozen before adaptive budget reduction; Schlick Fresnel with F0 = 0.05 and the reference's roughness-lerped exponent `lerp(4, 0, roughness)`.
5. **Hi-Z Conservative SSR** — a standalone direct-depth DDA, REWRITTEN COMPLETE in the uber-RT reference's own pixel-scaled world (y-down, z in far-plane units, FOV-corrected so the space is exact metric view space — the previous port's bare y-flip and normalized z were the two root causes of the reflections appearing in unnatural positions): 0.1 lift, unconditional first-sample bounce, snapped cell-crossing DDA strides, the verbatim three-window hit test fed by the RG8 RTF prepass (a frame-stable thickness-continuity walk + color-gradient roughness), the thin-surface pre-gate, before-behind restoration, the `drtf.y ≥ 0.1` roughness promotion, the unconditional still-going-into-the-scene fallback, the normal-disagreement gate, and the reference's additive merging coefficients (brightness dimming, roughness damping, orientation bias). Reads the depth buffer directly (no Hi-Z pyramid dependency), so it runs without requiring the Ambient Occlusion effect — the long-distance-reflection implementation.

**Quality** — `EFX_SSR_Quality`: Performance / Balanced / Quality / Ultra / Global. Maps per-implementation to **Ray Resolution** (march steps) and **Hit Refinement** (bisection iterations): Stochastic SSR 16/32/48/64 + 2/4/4/4; Adaptive Thickness 12/32/64/128 + 2 (the reference's own tiers are 12/32/128 — Performance is its Normal default, Balanced its High tier); Linear Trace 16/32/32/32 + 0/0/4/4 (a constant-stride mirror march; Quality and Ultra add the crossing bisection); Exponential Trace 12/20/28/36 + 2/3/4/4; Glossy Blend 17/65/161/321 + 0 (the glossy-blend lineage's own RayInc preset ladder; stride growth decreases per tier: 2.0/1.14/1.045/1.02); Hi-Z Conservative 128/256/384/512 + 0 (the reference's own 256-stride budget is the Balanced tier). Global resolves to the Framework's centralized quality level.

### Reflections
- **`EFX_SSR_Implementation`** *(int/combo)* — **Implementation**: the six selectors above, in source order.
- **`EFX_SSR_Quality`** *(int/combo)* — **Quality**: the tier ladder documented above.
- **`EFX_SSR_Strength`** *(float/slider)* — **Strength**: reflection blend strength (the composite opacity on the reflection layer); 0 = neutral (skips all work), 1 = reference, range expanded to 2 for more pronounced reflections.
- **`EFX_SSR_Intensity`** *(float/slider)* — **Intensity**: reflection brightness multiplier on the hit color (composite pass); 1 = natural, range expanded to 4 for HDR-strength reflections.
- **`EFX_SSR_RayLength`** *(float/slider)* — **Ray Length**: march reach scale (0.001–0.2, default 0.02); maps to each implementation's native reach law (Stochastic length scale, Adaptive Thickness's unclamped 4.0 span, Linear Trace step size, the Exponential/Glossy stride bases, Conservative DDA's screen-diagonal march cap).
- **`EFX_SSR_FieldOfView`** *(float/slider)* — **Camera Field Of View**: the game's FoV in the axis selected below (30–120°, default 75 — aligned with the suite-wide 75° the GI/AO/Virtual Lights cameras and the framework global use; the former 70 default reconstructed a different world than the sibling effects whenever both ran); drives the view-space reconstruction for all implementations and the Conservative core's pixel-view FOV correction. Match the game for correct geometry.
- **`EFX_SSR_FieldOfViewAxis`** *(int/combo)* — **Field Of View Axis**: Vertical (default — the stochastic, adaptive-thickness, exponential-stride and glossy-blend lineages) or Horizontal (the linear-trace lineage — what most games advertise).
- **`EFX_SSR_Roughness`** *(float/slider)* — **Roughness**: ray-direction scatter, per-lineage interpreted. The Stochastic core consumes the shared value directly (0.1 is its own reference default); the four mirror-only lineages (Adaptive Thickness, Linear Trace, Exponential, Conservative DDA) compensate the shared 0.1 default so the shipped state is each reference's pure mirror, and raising Roughness above 0.1 scatters them exactly as the slider promises; Glossy Blend drives the mirror/hemisphere blend exponent.
- **`EFX_SSR_ReflectionSource`** *(int/combo)* — **Reflection Source**: Current Frame (every reference's choice) or Pristine Frame (pre-effect capture, inspection only).
- **`EFX_SSR_EnvironmentColor`** *(float3/color)* — **Environment Color**: fill for rays that neither hit geometry nor take the sky fallback; the miss composites this color through the same shaping as a hit, bounded by the conservation composite. Default black (no fill, bit-identical).
- **`EFX_SSR_SkyFallback`** *(bool/toggle)* — **Sky Fallback**: the adaptive-thickness reference's EnableRayFallback promoted to all six (default off; the reference's mask now includes its fresnelFade grazing term).
- **`EFX_SSR_SurfaceTarget`** *(int/combo)* — **Surface Target Mode**: All / Floors / Walls / Ceilings / Floors + Ceilings receiver-orientation gating by `normal.y`. Applied across all six implementations.
- **`EFX_SSR_SurfaceAngle`** *(float/slider)* — **Surface Angle Threshold**: the `|normal.y|` band separating floors/walls/ceilings for the Surface Target Mode (0–1, default 0.5 = the reference threshold).
- **`EFX_SSR_FilterRadius`** *(float/slider)* — **Filter Radius**: the roughness-driven spatial filter's tap spacing in pixels; 0 = no filter (the exponential-stride reference's early-out).
- **`EFX_SSR_NormalAwareFilter`** *(float/slider)* — **Normal-Aware Filter**: adds a normal-agreement edge stop to the composite's spatial filter (fed by the estimate pass's stored trace normals, decoded through the shared unbiased `EFX_RT_OctDecode`). Default 0.

### Reflections: Surface Detail
- **`EFX_SSR_Detail`** *(float/slider)* — **Detail**: bump micro-normal perturbation scale; backbuffer-luma-gradient normal perturbation, 0 = geometric normal only.
- **`EFX_SSR_DetailRadius`** *(float/slider)* — **Detail Radius**: the luma-gradient tap spacing (1 = the reference's one-pixel gradient).
- **`EFX_SSR_NormalRadius`** *(float/slider)* — **Normal Sample Radius**: spacing of the depth differences the traced normal is reconstructed from (1.0 = one-pixel reconstruction; higher widens the baseline for grazing-surface stability).
- **`EFX_SSR_BentNormalBias`** *(float/slider)* — **Bent Normal Guidance** (renamed from "Bent Normal Bias" to match the Global Illumination consumer's naming for the same shared bent-normal bus): reorients rough reflection lobes toward the shared bent-normal bus (the AO effect's GTAO bent normals), roughness-scaled so mirrors keep exact geometry. Default 0 (bit-identical).

### Reflections: Trace March
- **`EFX_SSR_JitterPattern`** *(int/combo)* — **Jitter Pattern**: the per-pixel phase source — Interleaved Gradient (default) or Blue Noise; consumed by all six implementations (and the Conservative core's RTF walk direction).
- **`EFX_SSR_StrideJitter`** *(float/slider)* — **Stride Jitter**: the march-phase jitter amplitude — the Stochastic core's start/advance phase (while accumulating) and the Adaptive Thickness core's K-space start phase (frame-stable, its reference's EnableRayJitter). 1 = the reference's ON default; 0 = the deterministic midpoint.
- **`EFX_SSR_ThicknessScale`** *(float/slider)* — **Thickness Scale**: multiplier on every implementation's own acceptance band (the stochastic dynamic thickness, the adaptive THICKNESS_THRESHOLD, the linear DepthThickness, the exponential SSR_ACCEPT_RANGE, the glossy RAYDEPTH, the conservative prepass-fed window). 1 = the reference value.

### Reflections: Hit Response
- **`EFX_SSR_SourceClamp`** *(float/slider)* — **Source Brightness Limit**: bounds the reflected sample's luminance to a multiple of the receiver's own (0 = off, the reference behaviour).
- **`EFX_SSR_ReflectionThreshold`** *(float/slider)* — **Reflection Brightness Threshold**: dims sub-threshold source pixels toward zero; through the conservation composite a dimmed hit also loses blend weight, so dark sources fade out gracefully. Default 0 (bit-identical).
- **`EFX_SSR_ConfidenceThreshold`** *(float/slider)* — **Confidence Threshold**: discards hits whose per-implementation confidence is below the value (0 keeps every reference hit).
- **`EFX_SSR_GeometryEdgeMask`** *(float/slider)* — **Geometry Edge Masking**: fades reflections around silhouettes via neighbor-normal disagreement (the adaptive-thickness reference's geoMask; its EDGE_MASK_THRESHOLD ships 1.0).
- **`EFX_SSR_ConeTracing`** *(bool/toggle)* — **Roughness Cone Tracing**: the ONLY mip path — sample the shared scene mip pyramid at the roughness-cone LOD (requires Global Illumination enabled; stale pyramid falls back). Default off (every reference fetches full resolution; the previous unconditional hit-distance LOD — the primary dark-patch cause — is removed).

### Reflections: Material Response
- **`EFX_SSR_FresnelExponent`** *(float/slider)* — **Reflection Exponent**: the Schlick angle-falloff power (5 = physical default). Glossy Blend uses its reference's roughness-lerped exponent `lerp(4, 0, roughness)` instead.
- **`EFX_SSR_F0`** *(float/slider)* — **Base Reflectivity (F0)**: the normal-incidence reflectivity of the Schlick term every implementation now shares (the former 'Override Base Reflectivity' toggle was removed and this single always-active control replaced the per-implementation reference values — 0.04 is the dielectric default; set 1.0 to reproduce the Stochastic mirror default, 0.5 the Adaptive Thickness reference, 0.05 the Glossy Blend reference).

### Reflections: Advanced
- **`EFX_SSR_MotionFade`** *(float/slider)* — **Reflection Motion Fade**: motion-weighted attenuation of the temporal history blend (0 = fully responsive).
- **`EFX_SSR_SurfaceRoughness`** *(float/slider)* — **Surface Roughness**: grazing-angle roughness modulation (blurs reflections at grazing normals while camera-facing reflections stay sharp). Default 0.

### Adaptive Sampling / Blending / Film Grain / Depth Buffer / Motion Vectors
Standard shared-contract groups (Override toggles first). The Motion Vectors group carries the full temporal-consumer contract (Motion Confidence, History Weight, History Clamp, Adaptive Feedback, Motion Decay, Catmull-Rom History, Oklab Temporal Blend) consumed by the shared `EFX_RT_TemporalHistory` resolve; the history-weight ceiling additionally scales DOWN with receiver depth (far receivers carry the largest reprojection error).

### Chromatic Aberration
- **`EFX_SSR_OverrideCA`** *(bool)* — **Override Chromatic Aberration**: When enabled, this effect applies its own chromatic aberration (the settings below) restricted to the areas or regions where the reflections are active, layered on top of the framework's global full-screen CA pass; disabled by default — no local fringe is applied here and the frame inherits the framework's global Chromatic Aberration settings.
- **`EFX_SSR_CA`** *(int/combo)* — **Implementation**: LOCAL lens-fringe style, only active when Override Chromatic Aberration is enabled — the same shared `EFX_CA_Fringe` family the framework's Chromatic Aberration Implementation routes to (RGB Shift translates the red/blue channels radially, Radial Zoom scales them about the screen center, Spectral Dispersion sweeps a 7-wavelength prism-style dispersion, Spectral Fringe sweeps an 8-tap wavelength spread along the radial direction, Lens Profile applies the physical radial model). Items: None / RGB Shift / Radial Zoom / Spectral Dispersion / Spectral Fringe / Lens Profile. None costs nothing: the fringe signal short-circuits to exactly zero before any chromatic-aberration sampling happens. The fringe applies only where the reflections actually contribute (the composite's reflection-weight gate).
- **`EFX_SSR_CAStrength`** *(float/slider)* — **CA Strength**: LOCAL override of the framework's CA Strength — displacement magnitude of the selected chromatic-aberration style; 0 disables the fringing entirely. Range 0–1, step 0.01.
- **`EFX_SSR_CASpread`** *(float/slider)* — **CA Spread**: LOCAL override for the framework's CA Spread (the spatial spread of the chromatic-aberration fringe) — 1.0 (the default) keeps each style's calibrated displacement, higher values widen the fringe area, lower values tighten it. Applies only while Override Chromatic Aberration is enabled; otherwise the framework global on control texel 9 is inherited. Range 0–2, step 0.01.

### Debanding & Dithering / Debug
Standard shared-contract groups (Override toggles first). Debug view 6 = Reflection radiance (R) / hit confidence (G) / state code (B).

### Private resources
`EFX_SSR_Temporal` (full-res RGBA16F, the Estimate output — RGB = reflection radiance, A = resolved region factor), `EFX_SSR_HitNormals` (full-res RG16F, octahedral trace normals for the normal-aware filter), `EFX_SSR_RTF` (full-res RG8, the Conservative core's thickness/roughness prepass — R = the frame-stable thickness-continuity walk, G = the color-gradient roughness), and `EchelonFX_ReflectionHistory` (full-res RGBA16F frame-tagged shared bus history, declared once in `EchelonFX_RayTracing.fxh`). The 4-pass chain: SSRThickness (the RTF prepass, early-outing for the other five implementations) → SSREstimate (march + temporal resolve) → SSRComposite (per-implementation Fresnel + the conservation identity `lerp(src, spec/c, c)` via `EFX_CompositeMasked`) → SSRStoreHistory (frame tag).

### Composite model
The conservation identity is completed for all six implementations: the blend weight carries the layer's own magnitude (c = saturate(peak(spec))) and the replacement layer is the peak-normalized color, so `blended = src·(1−w·c) + spec·w` — energy-conserving, HDR-safe, and structurally incapable of darkening the receiver (a dark hit tints, a miss leaves the source bit-identical). Per-implementation depth fades follow each reference's own law (the stochastic late ramp, the exponential `saturate(1 − d/0.8)` from depth 0, the glossy `1 − pow(d, ITM(0.8))`, the conservative linear back-to-source past 0.9; the adaptive and linear references have no composite-side fade). Receiver boundaries are per-implementation too (0.85 stochastic, 0.8 exponential, 0.99 glossy, 0.999 adaptive/linear/conservative). The spatial filter's taps are coverage-weighted (a miss contributes nothing to either sum, the premultiplied-blur principle).
