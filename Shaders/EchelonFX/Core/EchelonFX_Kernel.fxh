/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Kernel

The framework control contract: declares the shared 13x1 control texture
and the pristine full-resolution capture that every EchelonFX effect
consumes by name, and owns the resolver helpers that turn the framework's
published globals - quality, blending, film grain, depth buffer, chromatic
aberration, ray tracing, adaptive sampling, motion vectors and debanding &
dithering - into each effect's effective per-pixel state.

=============================================================================*/
/*
 *
 * The "EchelonFX | Framework" effect (Core/EchelonFX_Framework.fx) is the
 * structural foundation of the group: it publishes the shared, global Quality,
 * Ray Tracing, Adaptive Sampling, Blending, Chromatic Aberration, Depth
 * Buffer and Debanding & Dithering settings, a per-frame depth-buffer presence
 * verdict and the global Debug view selector into the tiny shared control
 * texture declared below, and
 * captures the pristine, pre-effect frame into the shared full-resolution
 * capture texture so every effect can render the shared Split Screen A/B
 * diagnostic. Every EchelonFX effect includes this header and therefore shares
 * both textures by name (the ReShade cross-file same-name texture merge
 * mechanism), then resolves its effective system values
 * through the helpers in this header.
 *
 * Resolution semantics (inheritance ON out of the box):
 *  - Each effect keeps ONE "Depth Buffer", ONE "Chromatic Aberration" (only
 *    where the chromatic-aberration system is part of the effect's contract)
 *    and ONE "Blending" UI group. The "Override ..." toggle is the FIRST
 *    setting of its group. When it is disabled (default) the effect inherits
 *    the framework globals; when enabled, the effect's own values win.
 *  - Depth-range configuration resolves through the shared EFX_DepthState
 *    struct (EFX_Kernel_DepthState) and applies through EFX_Kernel_DepthGate:
 *    one resolver and one gate for the whole group, no per-effect depth
 *    logic. The gate collapses to full screen when depth is unusable or the
 *    Full Screen preset is selected (no depth sample), otherwise applies the
 *    corrected shared band mask (EFX_DepthBandMask in EchelonFX_Common.fxh)
 *    times the effect's presence factor; EFX_CompositeMasked fades the raw
 *    layer by that factor in every blend mode.
 *  - Quality selectors expose a trailing "Global" entry (value 4). Global
 *    resolves to the framework quality level; any other entry is the
 *    effect's own level.
 *  - The Debug view resolves through EFX_Kernel_Debug: while the framework
 *    publishes a non-Normal global Debug view (anything but entry 0), that
 *    global selection drives every effect's diagnostic output; a Normal
 *    global selection hands control back to each effect's own Debug group.
 *  - The Debanding & Dithering resolve through EFX_DebandDitherState
 *    (EFX_Kernel_DebandDitherState) and apply through EFX_Kernel_DebandDither:
 *    one resolver and one processing stage for the whole group, applied by
 *    every integrating effect to its composite output after EFX_CompositeMasked
 *    and before the shared debug compositor (debanding first, dithering last,
 *    so dither is the final operation before the quantizing back-buffer write).
 *    Both systems default to Off everywhere - with the framework enabled or
 *    not - so a fresh configuration renders bit-identically to the previous
 *    release and pays nothing until a system is switched on. The stage is
 *    applied to composite outputs only; effects whose contract defines a
 *    pass-through fallback may keep that specific path untouched (the
 *    depth-unavailable path of the virtual lights does).
 *  - The "Debug" group is declared last in every file, so it sorts last.
 *
 * Shared debug view contract (indices are a stored-preset contract):
 *  0 Normal              - the effect's regular output (debug off)
 *  1 Split Screen A/B    - one half: the pristine frame captured by the
 *                          framework before any EchelonFX effect ran; the other
 *                          half: the processed frame through this effect. The
 *                          framework's global "Split screen side" selector
 *                          (framework-only, first setting of its Debug group)
 *                          decides the layout: Right (default) shows the
 *                          pristine frame on the left and the processed frame
 *                          on the right; Left swaps the halves.
 *                          Chain-safe under both layouts: every split-screen
 *                          effect re-establishes the pristine half and the
 *                          cumulative processed half, so with the framework
 *                          ordered first the final visible frame is exactly
 *                          original-versus-full-stack (mirrored when Left).
 *  2 Raw Effect          - the effect's unblended layer
 *  3 Absolute Difference - |final - source| x 4
 *  4 Signed Contribution - (final - source) x 4 around mid gray
 *  5 Depth Buffer        - linearized depth with the background, foreground and
 *                          midground bands color-coded; the resolved depth
 *                          range (global or per-effect override) selects the
 *                          highlighted band, Custom Range highlights its
 *                          near/far span, and magenta flags an unusable depth
 *                          buffer (detection active or bufready_depth false)
 *  6 effect-specific diagnostic - supplied by the effect implementation
 *
 * Safety properties:
 *  - The framework writes a 0.5 magic value into texel0.a. While the magic is
 *    absent (the framework has not run since the effects were loaded),
 *    consumers resolve to the shipped EchelonFX defaults below instead.
 *    Render-target contents are never cleared, so once the framework has run
 *    its magic and published globals persist: a framework disabled after
 *    running keeps its last globals consumed until effects are reloaded
 *    (stale tunables - benign, never corruption), and a framework ordered
 *    after a consumer is one frame old. A disabled framework can never
 *    corrupt rendering: inheritance degrades, output does not.
 *  - Controls are tunables, not per-pixel data: reading a control texture
 *    one frame stale (framework ordered after a consumer) is visually
 *    identical, so no strict technique ordering is required for the globals.
 *    The Split Screen A/B capture, however, is frame data: keep the framework
 *    ordered first so its capture is pristine (a late framework would capture
 *    a partially processed frame into the diagnostic's left half only).
 *  - The depth-presence verdict is the framework's own degenerate-content
 *    check (a 24-point variation scan over the always-bound DepthBufferTex),
 *    so game menus and pre-rendered cinematics without usable depth
 *    deactivate every depth-dependent feature automatically while the
 *    framework runs. (ReShade silently dropped the legacy `bufready_depth`
 *    source string in 5.0; the per-effect `*_DepthAvailable` uniform that
 *    reads it is retained for the 4.x framework-off fallback but is no
 *    longer a hard gate when the framework runs - the variation scan
 *    subsumes both the availability check and the degenerate-content
 *    check.)
 *  - The depth-buffer baseline (texel 6.x, framework-only like the split-screen
 *    side) floors the near boundary of every depth range resolved through
 *    EFX_Kernel_DepthGate / EFX_Kernel_DepthGateD / EFX_DebugDepthView so
 *    effects utilizing the depth buffer do not apply to game UI elements: a
 *    baseline of 0.80 (slider 80) makes the Full Screen range [0.80, 1] instead
 *    of [0, 1] and floors the Custom Range near at 0.80, so depth effects start
 *    applying only past the UI threshold. 0 (slider 0) keeps the standard
 *    whole-depth behavior. Depth gating is centralized here: composite-stage
 *    consumers resolve through EFX_Kernel_DepthGate / EFX_Kernel_DepthGateD,
 *    which resolve the layer range and apply the baseline floor; the
 *    region-only helper for in-chain consumers (EFX_DepthRegion, Common.fxh)
 *    deliberately does NOT apply the baseline floor. The resolver fetches
 *    texel 6
 *    internally (precedent: the debug compositor fetches texel 3 for the
 *    split-screen side), so effect call sites are unchanged.
 *  - Cost: up to twelve tex2Dlod fetches of the 13x1 texture (texels 0-2
 *    always; texel 6 while the framework is running, via the depth-state
 *    resolver; texel 3 in the Split Screen A/B debug view and CA-capable
 *    effects while the Lens Profile style is active; texels 4-5 in effects
 *    that integrate the Debanding & Dithering; texel 9 in CA-capable effects
 *    (the shared CA spread) and the Adaptive Sampling consumers; texels 7-8
 *    in ray-tracing-capable effects, via the RT-state resolver; texels 10-11
 *    in effects that integrate the shared Film Grain) plus a handful of
 *    selects per composite pixel shader; one full-resolution RGBA8 frame copy
 *    per frame while the framework is enabled. Both debanding and dithering
 *    default to Off, and the shared stage early-outs before any sampling when
 *    they are off, so a fresh configuration pays only the control-texel
 *    fetches. No branches beyond uniform selects; SM3.0-safe.
 *
 * Texel layout (13x1 RGBA16F; texels 0-5 are the shipped layout, unchanged):
 *   texel 0 = (DepthLayer, DepthNear, DepthFar, MAGIC 0.5)
 *   texel 1 = (DepthCull, DepthValid, CAMode, CAStrength)
 *   texel 2 = (BlendMode, Opacity, Quality, DebugMode)
 *   texel 3 = (DebugSplitSide, CA lens red amplitude_RESERVED, CA lens blue amplitude_RESERVED,
 *              CA lens radial power_RESERVED) - the Lens Profile shape
 *              parameters were retired: the lens description is now hardcoded
 *              (red=1.0, blue=1.0, power=1.0 + s*3.0 derived from strength)
 *              and the framework publishes stub sentinels (1.0, 1.0, 2.0) into
 *              .y/.z/.w. The .y/.z/.w channels stay reserved for the
 *              backward-compatible texel layout; consumers fall back to
 *              EFX_KERNEL_CA_LENS when the framework is not running
 *   texel 4 = (DebandMode, DebandStrength, DebandThreshold, DebandSampling)
 *   texel 5 = (DitherMode, DitherStrength, OutputBitDepth, RayTracingEnable)
 *              - the .w channel carries the framework's global Ray Tracing
 *              master switch (consumed by every ray-tracing-capable effect
 *              that has not enabled its own 'Override Ray Tracing')
 *   texel 6 = (DepthBaseline, AdaptiveSamplingEnable, SamplingPolicy, TargetFrameTimeMs) -
 *             the depth-buffer baseline floor in normalized linearized depth
 *             [0, 1] in .x (the slider publishes baseline / 100.0) and the
 *             global Adaptive Sampling master switch in .y (consumed by every
 *             adaptive-sampling-capable effect that has not enabled its own
 *             'Override Adaptive Sampling': when .y is on, .z selects the
 *             shared Sampling policy). The .w channel publishes the
 *             framework's target frame time in milliseconds (the Adaptive
 *             Sampling global default target; effects resolve their own
 *             effective budget target alongside it). The baseline and the
 *             master switches are framework-only (no per-effect override),
 *             fetched internally by the depth-state resolver like the
 *             split-screen side is fetched by the debug compositor. The
 *             fallback is 0.0 (standard whole-depth behavior, master switches
 *             off) when the framework is not running.
 *   texel 7 = (RayTracingEnable, RayLength, CameraFOV, TemporalJitter) -
 *             the global Ray Tracing master switch in .x (1.0 enabled, 0.0
 *             disabled; also published in texel 5.w for backward compat), the
 *             shared Ray Length multiplier in .y, the shared Camera Field Of
 *             View in .z (degrees, aspect-corrected vertical), and the shared
 *             Temporal Jitter toggle in .w. Framework-only; the
 *             EFX_Kernel_RTState resolver fetches texels 7-8 together.
 *   texel 8 = (JitterPattern, RaySpread_RETIRED, Scatter_RETIRED, Dispersion_RETIRED) -
 *             the shared Jitter Pattern selector in .x (0 = Interleaved
 *             Gradient, 1 = Blue Noise), the only live channel of this texel.
 *             The .y (Ray Spread), .z (Scatter) and .w (Dispersion) channels
 *             were removed from the framework globals (the uniforms
 *             EFX_Framework_RaySpread, the multi-Scatter strength and
 *             EFX_Framework_Dispersion were retired, together with every
 *             Ray Spread / Scatter / Dispersion parameter of
 *             EFX_Kernel_RTState); the framework publishes 0.0 here and the
 *             channels stay reserved and inert for the backward-compatible
 *             texel layout. Framework-only; the per-effect local RT
 *             parameter values apply when the framework is off.
 *   texel 9 = (CASpread, MinimumBudgetRatio, SkipLowDepthWeightColor, ScreenshotActive) -
 *             the framework-global CA Spread slider in .x (spatial spread of
 *             the chromatic-aberration fringe, 0-2, default 1.0), the
 *             framework's Adaptive Sampling global defaults in .y (Minimum
 *             Sample Budget Ratio) and .z (Skip Low Depth-Weight Color,
 *             reserved: no consumer yet),
 *             published alongside the per-effect Adaptive Sampling contract,
 *             and the screenshot guard in .w: 1.0 only while ReShade is
 *             capturing a screenshot ('screenshot' special uniform), consumed
 *             by the shared debug compositor to collapse the diagnostic views
 *             (2 and above) to Normal output for that frame so no screenshot
 *             accidentally records a diagnostic view; views 0 (Normal) and 1
 *             (Split Screen A/B) are unaffected. The CA Scattering channel
 *             that historically occupied .y is gone: the Gaussian diffusion
 *             of the chromatic channels was removed and the displaced-source
 *             fetches now do a direct back-buffer sample instead of the
 *             scatter blur. The spread applies to every CA mode (RGB Shift,
 *             Radial Zoom,
 *             Spectral Fringe, Lens Profile, Spectral Dispersion) and to
 *             every chromatic-aberration capable effect that has not enabled
 *             its own 'Override Chromatic Aberration'; per-effect overrides
 *             reroute only the style and strength (the spread stays the
 *             shared framework value). Framework-only; fallback is 1.0 (the
 *             slider default, preserving the shipped calibrated
 *             displacement) when the framework is off. The screenshot guard's
 *             fallback is 0.0 (diagnostics behave exactly as selected).
 */
#pragma once
#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "EchelonFX_Common.fxh"

// ---------------------------------------------------------------------------
// Shared control texture. Declared identically in every EchelonFX effect file
// (single source of truth: this header); the ReShade runtime merges same-name
// textures into one storage, which is exactly how the framework publishes its
// globals. Do not declare it anywhere else and never write to it from an
// effect other than the framework.
// Texel 12 is the freshness record (frame tag + epoch written every frame the
// framework runs): EFX_Kernel_FrameworkActive validates it so disabling the
// framework in the ReShade panel deactivates every framework-driven consumer
// path on the next frame (the control texels themselves keep their last
// written values while the technique is off, so the magic in texel 0.a alone
// cannot distinguish "running" from "stopped this session").
// ---------------------------------------------------------------------------
texture EchelonFX_FrameworkControls < pooled = false; > { Width = 13; Height = 1; Format = RGBA16F; };
sampler2D EFX_FrameworkControlsSampler { Texture = EchelonFX_FrameworkControls; };

// Pristine pre-effect frame, written once per frame by the framework's capture
// pass BEFORE any other EchelonFX effect renders (the framework must be ordered
// first). Consumed by the shared Split Screen A/B debug view in EFX_DebugOutput
// AND by the framework's motion-vector provider (the estimator's current-frame
// input); only the framework may write it. When the framework is not running
// the texture stays cleared and the debug view falls back to each effect's
// own unmodified input sample.
texture EchelonFX_FrameworkOriginal < pooled = false; > { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };
// A/B capture contract: the pristine half of the Split Screen diagnostic is
// quantized to the 8-bit format above. On scRGB/HDR10 color spaces the
// captured half therefore shows 8-bit quantization the live backbuffer does
// not have; the same RGBA8 format serves the motion estimator's current-frame
// input (symmetric quantization against the RGBA8 previous-frame history, so
// the match cost stays consistent). Upgrading to RGBA16F was weighed and
// declined (diagnostic-only fidelity gain plus a marginal motion-match
// fidelity gain vs ~2x memory for a full-screen extra target).
sampler2D EFX_FrameworkOriginalSampler
{
    Texture = EchelonFX_FrameworkOriginal;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Magic sentinel in texel0.a: 0.5 is exactly representable in binary16, so a
// cleared/never-written texture (all zeros) can never read as "alive".
static const float EFX_KERNEL_MAGIC = 0.5;

// Historical EchelonFX defaults, used verbatim when the framework is not
// running. They mirror the shipped per-system defaults, so a disabled
// framework renders bit-identically to the previous release.
static const int   EFX_KERNEL_DEPTH_LAYER = 0; // Full Screen
static const float EFX_KERNEL_DEPTH_NEAR  = 0.0;
static const float EFX_KERNEL_DEPTH_FAR   = 1.0;
static const float EFX_KERNEL_DEPTH_CULL  = 0.02;
static const float EFX_KERNEL_DEPTH_BASELINE = 0.0; // standard whole-depth behavior (no UI exclusion)
static const int   EFX_KERNEL_CA_MODE     = 0; // None
static const float EFX_KERNEL_CA_STRENGTH = 0.1;
static const float3 EFX_KERNEL_CA_LENS    = float3(1.0, 1.0, 2.0); // Lens Profile stub sentinel: red amplitude, blue amplitude, radial power. The lens shape is now hardcoded (the slider trio was retired); this constant is the framework's published stub and the framework-off fallback, kept verbatim for backward compatibility.
static const int   EFX_KERNEL_BLEND_MODE  = 0; // Normal (effect's own regional composition)
static const float EFX_KERNEL_OPACITY     = 1.0;
// Compile-time fallback used when a local quality selector is set to Global
// and the Framework quality provider is inactive. Keep Balanced as the
// default; the harness compiles the concrete 0..3 tiers independently.
#ifndef EFX_KERNEL_QUALITY
    #define EFX_KERNEL_QUALITY 1 // Balanced
#endif
#if EFX_KERNEL_QUALITY < 0 || EFX_KERNEL_QUALITY > 3
    #error EFX_KERNEL_QUALITY must be a concrete quality tier from 0 to 3
#endif
static const bool  EFX_KERNEL_GRAIN_ENABLE = false; // Film Grain master switch off (pre-feature default)
static const int   EFX_KERNEL_GRAIN_IMPLEMENTATION = 0; // None
static const float EFX_KERNEL_GRAIN_AMOUNT = 0.0;
static const float EFX_KERNEL_GRAIN_SIZE   = 1.0;
static const float EFX_KERNEL_GRAIN_ANCHOR = 0.18;
static const float EFX_KERNEL_GRAIN_SHADOW_REACH    = 0.18;
static const float EFX_KERNEL_GRAIN_HIGHLIGHT_REACH = 0.5;
static const float EFX_KERNEL_GRAIN_DECORRELATION   = 0.0;
static const int   EFX_KERNEL_DEBAND_MODE      = 0; // Debanding system Off (pre-feature default)
static const float EFX_KERNEL_DEBAND_STRENGTH  = 0.75;
static const float EFX_KERNEL_DEBAND_THRESHOLD = 1.0; // one LSB of the resolved bit depth
static const int   EFX_KERNEL_DEBAND_SAMPLING  = 1; // Balanced
static const int   EFX_KERNEL_DITHER_MODE      = 0; // Dithering system Off (pre-feature default)
static const float EFX_KERNEL_DITHER_STRENGTH  = 1.0; // full-scale: +/- 0.5 LSB peak
static const int   EFX_KERNEL_BIT_DEPTH        = 0; // Auto (runtime macros)
static const int   EFX_QUALITY_GLOBAL     = 4; // trailing "Global" quality entry

// ---------------------------------------------------------------------------
// Helpers. Each composite pixel shader fetches the framework texels it
// consumes once (texels 0-2 and the baseline texel 6 unconditionally through
// the depth-state resolver; texel 3 for Split Screen A/B and CA while the Lens
// Profile style is active; texels 4-5 for effects that integrate the
// Debanding & Dithering stage) and then resolves every governed parameter
// through the selectors below.
//
// The framework uniform-trio contract: every framework-consuming COMPOSITE
// pass fetches texels 0 and 1 exactly once — the depth-presence verdict
// travels in texel 1, so any composite pass that routes the framework must
// be able to resolve it uniformly, whether or not its current code path
// consumes the verdict (debug-routing-only composite passes fetch the trio
// 0+1+2: 0 for the Active sentinel, 2 for the debug routing, 1 for the
// uniform-trio pairing invariant). Kernel stages that do not consume the
// depth-presence verdict (e.g. blur chain passes whose in-stage depth gate
// was removed) may fetch only texels 0 and 2. The source-contract validator
// pins the texel-0 fetch suite-wide and accepts texel-1 fetch at the
// composite level (texel1 >= 1 and texel1 <= texel0 per pass).
// ---------------------------------------------------------------------------
float4 EFX_Kernel_Texel(int index)
{
    // tex2Dlod keeps the helper free of implicit derivatives (fxc gradient
    // policy, see EFX_SampleColor). Literal indices constant-fold the UV.
    float x = (float(index) + 0.5) / 13.0;
    return tex2Dlod(EFX_FrameworkControlsSampler, float4(x, 0.5, 0.0, 0.0));
}

bool EFX_Kernel_Active(float4 texel0)
{
    return abs(texel0.a - EFX_KERNEL_MAGIC) < 0.05;
}

// Freshness-aware framework-active verdict (the single source every consumer
// uses for EFX_FWActive): the texel 0 magic alone persists after the framework
// is disabled (control texels keep their last written values), so the verdict
// also validates the framework's per-frame freshness record in texel 12
// against the frame tag/epoch of the current frame or the frame before it.
// The previous-frame allowance covers pass-order drift (a consumer that renders
// before the framework in the same frame still sees the record written one
// frame ago) and gives a one-frame grace at the disable boundary instead of a
// same-frame glitch. The tag values are small integers (period 2047), exactly
// representable in the RGBA16F storage. When the framework never ran this
// session, texel 12 is zero and both comparisons fail - inactive.
bool EFX_Kernel_FrameworkActive(float4 texel0, int frameCount)
{
    if (!EFX_Kernel_Active(texel0)) return false;
    const float4 record = EFX_Kernel_Texel(12);
    const int prev = EFX_PreviousFrameIndex(frameCount);
    const bool current = abs(record.x - EFX_FrameTag(frameCount)) < 0.25
                      && abs(record.y - EFX_FrameEpoch(frameCount)) < 0.25;
    const bool previous = abs(record.x - EFX_FrameTag(prev)) < 0.25
                       && abs(record.y - EFX_FrameEpoch(prev)) < 0.25;
    return current || previous;
}

// Depth-presence verdict relayed by the framework: when the framework is
// running, its variation scan (texel 1.y) is authoritative (true when > 0.5);
// when the framework is not running, returns true unconditionally (the local
// *_DepthAvailable uniform is NOT consulted here — combine with it via
// EFX_Kernel_DepthUsable for the full usable-or-fallback verdict).
bool EFX_Kernel_DepthValid(float4 texel1, bool frameworkActive)
{
    return !frameworkActive || texel1.y > 0.5;
}

// Light depth-usable verdict for sites that need only the bool (not the full
// EFX_DepthState). Identical to state.usable in EFX_Kernel_DepthState: the
// framework's variation scan (texel 1.y) is authoritative when the framework
// runs; the local *_DepthAvailable (the 4.x bufready_depth source) is the
// framework-off fallback. ReShade 5.0+ silently drops bufready_depth, so a
// local-only check would always short-circuit on modern ReShade even when
// depth is genuinely usable. Callers that already hold the full DepthState
// should use state.usable directly; this helper is for sites that fetch only
// texel 0 + texel 1 (the lightweight two-texel form, e.g. the DoF CoC tile
// probe, the TAA depth-agreement term, the Atrous depth edge stop).
bool EFX_Kernel_DepthUsable(bool localDepthReady, bool frameworkActive, float4 texel1)
{
    return (frameworkActive || localDepthReady) && EFX_Kernel_DepthValid(texel1, frameworkActive);
}

// Split Screen A/B side selector relayed by the framework: Right (default,
// the shipped layout) shows the pristine frame on the left half and the
// processed frame on the right half; Left swaps the halves. When the
// framework is not running, the shipped Right layout applies.
bool EFX_Kernel_DebugSplitLeft(float4 texel3, bool frameworkActive)
{
    return frameworkActive && texel3.x > 0.5;
}

// Effective-value selectors: the per-system Override toggle routes to the
// effect's own value; otherwise the framework global applies, falling back to
// the shipped default when the framework is not running.
float EFX_Kernel_PickF(bool useLocal, float localValue, bool frameworkActive, float globalValue, float fallback)
{
    return useLocal ? localValue : (frameworkActive ? globalValue : fallback);
}
int EFX_Kernel_PickI(bool useLocal, int localValue, bool frameworkActive, int globalValue, int fallback)
{
    return useLocal ? localValue : (frameworkActive ? globalValue : fallback);
}

// Quality resolution: entries 0-3 are the effect's own level; the trailing
// "Global" entry (EFX_QUALITY_GLOBAL) resolves to the framework quality,
// or the shipped default when the framework is not running.
// Hand-edited presets bypass ReShade's UI combo clamping, so unknown tiers
// resolve deterministically instead of leaking into consumers that would
// otherwise disagree (the quality-scale helper mapped them to Balanced while
// the ring-structure helpers mapped them to Ultra): values between 0 and
// Global pass through, values above Global inherit the framework level and
// negative values floor at Performance, and the inherited/fallback level is
// clamped to the concrete 0-3 ladder as well.
int EFX_Kernel_Quality(int localQuality, bool frameworkActive, int globalQuality, int fallback)
{
    int local = clamp(localQuality, 0, EFX_QUALITY_GLOBAL);
    if (local != EFX_QUALITY_GLOBAL) return local;
    return clamp(frameworkActive ? globalQuality : fallback, 0, EFX_QUALITY_GLOBAL - 1);
}

// Debug resolution: a non-Normal global Debug view (any value other than 0)
// published by the framework drives EVERY effect's diagnostic output; the
// Normal global entry hands control back to each effect's own Debug group.
// When the framework is not running, the per-effect selector rules.
int EFX_Kernel_Debug(int localDebug, bool frameworkActive, int globalDebug)
{
    return (frameworkActive && globalDebug != 0) ? globalDebug : localDebug;
}

// ---------------------------------------------------------------------------
// Centralized depth-range state. Every EchelonFX effect resolves its entire
// effective Depth Buffer configuration through this one call (single source
// of truth; no effect keeps its own copy of the resolution or gating logic).
// ---------------------------------------------------------------------------
struct EFX_DepthState
{
    int layer;       // resolved Depth Range preset: 0 Full Screen, 1 Foreground,
                     // 2 Midground, 3 Background, 4 Midground + Background, 5 Custom Range
    float nearBound; // resolved depth-range near boundary (normalized linearized depth)
    float farBound;  // resolved depth-range far boundary
    float cull;      // resolved Culling softness (transition width at both boundaries)
    float baseline;  // resolved depth-buffer baseline floor (normalized linearized depth
                     // [0, 1]); the near boundary of every depth range is floored at this
                     // value so depth-buffer effects do not apply to UI elements below the
                     // baseline. 0 keeps the standard whole-depth behavior.
    bool usable;     // depth may be sampled: the framework's depth-presence verdict
                     // (the 24-probe variation scan published in texel 1.y) when the
                     // framework runs, otherwise the effect's own bufready_depth
                     // source (the 4.x framework-off fallback)
};

// One-call resolver replacing the former per-effect boilerplate. The per-effect
// "Override Depth Buffer" toggle routes to the effect's own controls; otherwise
// the framework globals published in texel 0 (layer/near/far) and texel 1.x
// (cull) apply, falling back to the shipped defaults when the framework is
// not running. The usability verdict lets the framework's variation verdict
// (texel 1.y) stand alone when the framework runs - the legacy bufready_depth
// source string was silently dropped in ReShade 5.0 and stays false on 5.0+,
// so a hard AND would silently disable every depth-dependent feature on
// modern ReShade; the variation scan samples the always-bound DepthBufferTex
// directly and subsumes both the availability check (a bound-but-empty
// plane has zero variation) and the degenerate-content check, so it is the
// single reliable depth-presence signal. localDepthReady (the per-effect
// *_DepthAvailable uniform) remains the fallback ONLY when the framework is
// off (the 4.x path where bufready_depth is still recognized). The depth-buffer baseline
// (texel 6.x) is a framework-only setting with no per-effect override (like the
// split-screen side): the resolver fetches it internally when the framework is
// running, falling back to 0.0 (standard whole-depth behavior) otherwise, so
// effect call sites are unchanged. The baseline floors the near boundary of
// every depth range so depth-buffer effects do not apply to UI elements below
// the threshold (see the gate below).
EFX_DepthState EFX_Kernel_DepthState(bool overrideDepth, int localLayer, float localNear, float localFar,
                                     float localCull, bool localDepthReady,
                                     bool frameworkActive, float4 texel0, float4 texel1)
{
    EFX_DepthState state;
    state.layer = EFX_Kernel_PickI(overrideDepth, localLayer, frameworkActive, (int)texel0.x, EFX_KERNEL_DEPTH_LAYER);
    // Clamp the resolved depth-layer selector to the in-contract [0, 5] range,
    // mirroring EFX_Kernel_Quality's clamp. A hand-edited preset storing an
    // out-of-contract value (e.g. 99) would otherwise propagate. Negative
    // values clamp to 0 (Full Screen), preserving the gate's zero-baseline
    // fetch skip (Full Screen + zero baseline returns p early without sampling
    // depth); values above 5 clamp to 5 (Custom Range), the closest in-contract
    // behavior for an out-of-contract high value — Custom Range with the
    // default near/far of (0, 1) behaves like Full Screen at the band level
    // but the gate's `layer > 0` check still pays the depth fetch.
    state.layer = clamp(state.layer, 0, 5);
    state.nearBound = EFX_Kernel_PickF(overrideDepth, localNear, frameworkActive, texel0.y, EFX_KERNEL_DEPTH_NEAR);
    state.farBound = EFX_Kernel_PickF(overrideDepth, localFar, frameworkActive, texel0.z, EFX_KERNEL_DEPTH_FAR);
    state.cull = EFX_Kernel_PickF(overrideDepth, localCull, frameworkActive, texel1.x, EFX_KERNEL_DEPTH_CULL);
    state.usable = (frameworkActive || localDepthReady) && EFX_Kernel_DepthValid(texel1, frameworkActive);
    // Framework-only baseline (no per-effect override): fetch texel 6 when the
    // framework is running, fall back to 0.0 (standard whole-depth behavior)
    // otherwise. The fetch follows the EFX_DebugOutput precedent for
    // framework-only settings (the split-screen side fetches texel 3 the same
    // way). saturate clamps hand-edited presets that publish an out-of-range
    // value into [0, 1].
    state.baseline = frameworkActive ? saturate(EFX_Kernel_Texel(6).x) : EFX_KERNEL_DEPTH_BASELINE;
    return state;
}

// The single region application point shared by every effect composite. Returns
// the factor in [0,1] that EFX_CompositeMasked uses to fade the effect's raw
// layer toward the untouched source (in every blend mode):
//  - depth unusable: the depth gate collapses to full screen — the framework's
//    menu/cinematic detection deactivates the depth-DEPENDENT part of the gate,
//    never the whole effect — and only the effect-presence factor remains.
//  - Full Screen with a zero baseline: exactly the presence factor; no depth
//    sample is taken (the standard whole-depth behavior at baseline 0).
//  - otherwise: the depth-buffer baseline floors the near boundary of the
//    resolved range (so depth-buffer effects do not apply to UI elements below
//    the baseline), then the corrected shared band mask x presence. A positive
//    baseline makes Full Screen behave like Custom Range [baseline, 1] (it
//    fetches depth where the zero-baseline Full Screen does not). The floored
//    near boundary is clamped back to the resolved far boundary: when the
//    baseline exceeds the preset's far edge (Foreground [0, 1/3] under the
//    shipped 0.80 baseline) the band is genuinely empty - the un-clamped form
//    silently re-normalized the inverted pair into a shifted [far, baseline]
//    band, applying the effect to depths the baseline is documented to
//    exclude. The selected region is always a subset of [baseline, 1].
float EFX_Kernel_DepthGate(float2 uv, EFX_DepthState state, float presence)
{
    float p = saturate(presence);
    if (!state.usable) return p;
    // Full Screen with a zero baseline skips the depth fetch (standard whole-
    // depth behavior). A positive baseline promotes Full Screen to a depth-
    // fetch on [baseline, 1] so UI below the threshold is excluded.
    if (state.baseline <= 0.0 && state.layer <= 0) return p;
    float2 range = EFX_DepthLayerRange(state.layer, state.nearBound, state.farBound);
    range.x = min(max(range.x, state.baseline), range.y);
    return EFX_DepthBandMask(EFX_SampleDepth(uv), range.x, range.y, state.cull) * p;
}

// Pre-sampled-depth variant of the gate for composites that already hold the
// pixel's own ReShade-normalized linearized depth for their effect mathematics
// (the depth-of-field CoC/classification, the bloom chain gating). The uv form
// above would re-fetch the same texel through EFX_SampleDepth, so this variant
// consumes the caller's sample instead: d must come from EFX_SampleDepth at the
// same uv (identical clamp and linearization), which makes the two forms
// bit-identical while removing the duplicated depth fetch. The collapsed cases
// (depth unusable, Full Screen with a zero baseline) ignore d exactly like the
// uv form; a positive baseline still floors the near boundary.
float EFX_Kernel_DepthGateD(float d, EFX_DepthState state, float presence)
{
    float p = saturate(presence);
    if (!state.usable) return p;
    if (state.baseline <= 0.0 && state.layer <= 0) return p;
    // Same structure as the uv form above: the range resolution only runs on
    // the gated path (identical result, the collapsed cases never touch it).
    float2 range = EFX_DepthLayerRange(state.layer, state.nearBound, state.farBound);
    range.x = min(max(range.x, state.baseline), range.y);
    return EFX_DepthBandMask(d, range.x, range.y, state.cull) * p;
}

// ---------------------------------------------------------------------------
// Shared debug view system.
// ---------------------------------------------------------------------------
// Depth-buffer diagnostic: linearized depth in grayscale with the named
// layers color-coded. depthMode follows the shared Depth Buffer contract
// (0 Full Screen, 1 Foreground, 2 Midground, 3 Background, 4 Midground +
// Background, 5 Custom Range): Full Screen shows all three canonical bands as
// a color-coded layer map, the named layers highlight their own band through
// the exact EFX_DepthLayerRange resolution the gate itself uses (so the
// composite Midground + Background preset highlights its true 1/3..1 span),
// and Custom Range highlights the near/far span with the shared culling
// softness. The band factors come from the exact corrected EFX_DepthBandMask
// the depth gate itself uses, so the diagnostic always mirrors what the depth
// system actually selects (near plane fully inside Foreground, sky fully
// inside Background/Midground + Background, interior full strength,
// degenerate custom ranges empty). The depth-buffer baseline (depthBaseline)
// floors the highlighted band's near boundary exactly like the gate, and a
// baseline mask dims the region below the threshold so the excluded UI strip
// is always visible (at baseline 0 the mask is 1 everywhere, so the standard
// whole-depth view is bit-identical to the former form). An unusable depth
// buffer (the framework's variation verdict reports no usable depth, or on
// 4.x without the framework the per-effect *_DepthAvailable uniform is
// false) renders solid magenta so the reason depth-dependent effects
// deactivate is always visible.
static const float3 EFX_DEBUG_TINT_FOREGROUND = float3(1.00, 0.42, 0.18);
static const float3 EFX_DEBUG_TINT_MIDGROUND  = float3(0.35, 1.00, 0.45);
static const float3 EFX_DEBUG_TINT_BACKGROUND = float3(0.30, 0.62, 1.00);
// Composite Midground + Background highlight: a teal distinct from every
// canonical-layer tint and from the Custom Range yellow.
static const float3 EFX_DEBUG_TINT_MIDGROUND_BACKGROUND = float3(0.24, 0.82, 0.74);
static const float3 EFX_DEBUG_TINT_CUSTOM     = float3(1.00, 0.85, 0.30);
float4 EFX_DebugDepthView(float2 uv, int depthMode, float depthNear, float depthFar, float depthCull, bool depthUsable, float depthBaseline)
{
    if (!depthUsable) return float4(1.0, 0.0, 1.0, 1.0);
    float d = saturate(EFX_SampleDepth(uv));
    float fg = EFX_DepthBandMask(d, 0.0, 1.0 / 3.0, depthCull);
    float bg = EFX_DepthBandMask(d, 2.0 / 3.0, 1.0, depthCull);
    float mg = EFX_DepthBandMask(d, 1.0 / 3.0, 2.0 / 3.0, depthCull);
    // The baseline mask dims the region below the depth-buffer baseline so
    // the excluded UI strip is always visible. At baseline 0 the band mask
    // returns 1 everywhere (nearBound <= 0 skips the near ramp), so the
    // standard whole-depth view is bit-identical to the former form.
    float baselineMask = EFX_DepthBandMask(d, depthBaseline, 1.0, depthCull);
    // For the named presets (Foreground/Midground/Background) the canonical
    // third is always highlighted and the baselineMask dims the excluded
    // region below the baseline; for the composite (Midground + Background)
    // and Custom Range presets the baseline floors the near boundary exactly
    // like the gate (including the far-edge clamp).
    float2 range = EFX_DepthLayerRange(depthMode, depthNear, depthFar);
    range.x = min(max(range.x, depthBaseline), range.y);
    float3 tint = (depthMode == 1) ? EFX_DEBUG_TINT_FOREGROUND
                : (depthMode == 2) ? EFX_DEBUG_TINT_MIDGROUND
                : (depthMode == 3) ? EFX_DEBUG_TINT_BACKGROUND
                : (depthMode == 4) ? EFX_DEBUG_TINT_MIDGROUND_BACKGROUND
                : EFX_DEBUG_TINT_CUSTOM;
    float sel = (depthMode == 1) ? fg
              : (depthMode == 2) ? mg
              : (depthMode == 3) ? bg
              : EFX_DepthBandMask(d, range.x, range.y, depthCull);
    return (depthMode <= 0)
        ? float4(d * (fg * EFX_DEBUG_TINT_FOREGROUND + mg * EFX_DEBUG_TINT_MIDGROUND + bg * EFX_DEBUG_TINT_BACKGROUND) * baselineMask, 1.0)
        : float4(lerp(d.xxx * 0.3, d.xxx * tint, sel) * baselineMask, 1.0);
}

// Shared debug contract:
// 0 Normal, 1 Split Screen A/B, 2 Raw Effect, 3 Absolute Difference,
// 4 Signed Contribution, 5 Depth Buffer, 6 effect-specific diagnostic. The
// diagnostic is supplied by the effect implementation. depthMode/depthNear/
// depthFar/depthCull are the effect's RESOLVED depth-range values (global or
// overridden) so the Depth Buffer view always shows what the depth system
// actually gates by; depthUsable folds the availability source and the
// framework presence verdict.
float4 EFX_DebugOutput(float4 sourceColor, float4 rawColor, float4 finalColor, int debugMode, float3 diagnostic,
                       float2 uv, bool frameworkActive,
                       int depthMode, float depthNear, float depthFar, float depthCull, bool depthUsable)
{
    // Screenshot guard: while ReShade captures a screenshot, the framework
    // publishes 1.0 into control texel 9.w (EFX_Framework_ScreenshotActive)
    // and every diagnostic view (2 and above: Raw Effect, Absolute
    // Difference, Signed Contribution, Depth Buffer, effect-specific)
    // collapses to the processed frame, so a screenshot can never
    // accidentally record a diagnostic view that was left selected. Views 0
    // (Normal) and 1 (Split Screen A/B) are deliberately unaffected - a
    // deliberately framed A/B comparison screenshot stays valid. The fetch
    // runs only when a diagnostic view is actually selected (the composite
    // path pays nothing); with the framework inactive the guard is inert and
    // the views behave exactly as before (the shipped framework-off
    // behavior, like the split-side fallback).
    if (debugMode >= 2 && frameworkActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    if (debugMode == 1)
    {
        // Vertical split-screen A/B: one half is the pristine frame captured
        // by the framework before any EchelonFX effect ran (falling back to
        // this effect's own unmodified input when the framework is not
        // running); the other half is the processed frame through this
        // effect. The framework's global "Split screen side" selector decides
        // which half shows which: Right (default) keeps the pristine frame on
        // the left half, Left swaps them. The side is resolved here from the
        // framework's fourth control texel so the setting stays
        // framework-only: effects carry no per-effect counterpart and their
        // call sites are unchanged. tex2Dlod keeps the branch
        // derivative-free (SM3.0-safe).
        float4 original = frameworkActive
            ? tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv), 0.0, 0.0))
            : sourceColor;
        // With the framework inactive the side selector is meaningless (the
        // helper returns false regardless), so the texel-3 fetch is skipped
        // entirely and the pristine half defaults to the left (the shipped
        // Right-side fallback behavior).
        bool originalOnLeft = frameworkActive
            ? !EFX_Kernel_DebugSplitLeft(EFX_Kernel_Texel(3), true)
            : true;
        return ((uv.x < 0.5) == originalOnLeft) ? original : finalColor;
    }
    if (debugMode == 2) return rawColor;
    if (debugMode == 3) return float4(saturate(abs(finalColor.rgb - sourceColor.rgb) * 4.0), 1.0);
    if (debugMode == 4) return float4(saturate(0.5 + (finalColor.rgb - sourceColor.rgb) * 4.0), 1.0);
    if (debugMode == 5)
    {
        // The depth-buffer baseline is a framework-only setting (like the
        // split-screen side above): fetch texel 6 here so the diagnostic
        // mirrors what the gate actually applies, without touching effect
        // call sites. The fetch runs only in the Depth Buffer diagnostic
        // branch (debugMode 5), and only while the framework is running
        // (0.0 fallback = standard whole-depth behavior otherwise).
        float depthBaseline = frameworkActive ? saturate(EFX_Kernel_Texel(6).x) : 0.0;
        return EFX_DebugDepthView(uv, depthMode, depthNear, depthFar, depthCull, depthUsable, depthBaseline);
    }
    if (debugMode == 6) return float4(diagnostic, 1.0);
    return finalColor;
}

// ---------------------------------------------------------------------------
// Centralized Debanding & Dithering state. Every EchelonFX effect
// resolves its entire effective Debanding & Dithering configuration
// through this one call (single source of truth; no effect keeps its own copy
// of the resolution logic), exactly like the depth-range system above.
// ---------------------------------------------------------------------------
struct EFX_DebandDitherState
{
    int   debandMode;      // resolved Debanding system: 0 Off, 1 Standard, 2 Advanced
    float debandStrength;  // resolved Debanding strength in [0,1]
    float debandThreshold; // resolved Banding detection threshold in LSB units
    int   sampling;        // resolved Sampling quality: 0 Performance, 1 Balanced,
                           // 2 Quality, 3 Ultra (Global already resolved)
    int   ditherMode;      // resolved Dithering system: 0 Off, 1 Ordered, 2 Blue Noise
    float ditherStrength;  // resolved Dithering strength in [0,1]
    int   bitDepth;        // Output bit depth selector: 0 Auto, else the combo index (1=6-bit .. 4=16-bit; literal 6/8/10/16 also accepted)
};

// One-call resolver replacing per-effect boilerplate. The per-effect
// "Override Debanding & Dithering" toggle routes to the effect's own
// controls; otherwise the framework globals published in texel 4 (debanding
// mode/strength/threshold/sampling) and texel 5 (dithering mode/strength/bit
// depth) apply, falling back to the shipped pre-feature defaults when the
// framework is not running (both systems Off, so the stage is a no-op). The
// Sampling quality selector carries the trailing Global entry and resolves
// through the same EFX_Kernel_Quality mechanism as every quality selector,
// in two hops: an effect-local Global entry follows the framework's
// "Sampling quality" level (texel 4.w), and that level's own Global entry
// follows the framework Quality level - never a separate system.
EFX_DebandDitherState EFX_Kernel_DebandDitherState(bool overrideDD,
    int localDebandMode, float localDebandStrength, float localDebandThreshold, int localSampling,
    int localDitherMode, float localDitherStrength, int localBitDepth,
    bool frameworkActive, float4 texel4, float4 texel5, int frameworkQuality)
{
    EFX_DebandDitherState state;
    state.debandMode      = clamp(EFX_Kernel_PickI(overrideDD, localDebandMode, frameworkActive, (int)texel4.x, EFX_KERNEL_DEBAND_MODE), 0, 2);
    state.debandStrength  = saturate(EFX_Kernel_PickF(overrideDD, localDebandStrength, frameworkActive, texel4.y, EFX_KERNEL_DEBAND_STRENGTH));
    state.debandThreshold = max(EFX_Kernel_PickF(overrideDD, localDebandThreshold, frameworkActive, texel4.z, EFX_KERNEL_DEBAND_THRESHOLD), 0.0);
    // Two-hop quality resolution: the framework's own Sampling selector first
    // (its Global entry falls through to the framework Quality level), then
    // the effect-local entry against that resolved level. At the shipped
    // defaults (both selectors Global) this collapses to the framework
    // Quality level exactly as before. Like every other field of the state,
    // the effect-local entry participates only while the effect's "Override
    // Debanding & Dithering" toggle is enabled: with the override off, a
    // preset-stored non-Global local tier must not silently win over the
    // framework's Sampling selector, so it is routed through Global and the
    // two-hop resolution decides.
    int frameworkSampling = EFX_Kernel_Quality((int)texel4.w, frameworkActive, frameworkQuality, EFX_KERNEL_DEBAND_SAMPLING);
    state.sampling        = EFX_Kernel_Quality(overrideDD ? localSampling : EFX_QUALITY_GLOBAL,
                                               frameworkActive, frameworkSampling, EFX_KERNEL_DEBAND_SAMPLING);
    state.ditherMode      = clamp(EFX_Kernel_PickI(overrideDD, localDitherMode, frameworkActive, (int)texel5.x, EFX_KERNEL_DITHER_MODE), 0, 2);
    state.ditherStrength  = saturate(EFX_Kernel_PickF(overrideDD, localDitherStrength, frameworkActive, texel5.y, EFX_KERNEL_DITHER_STRENGTH));
    state.bitDepth        = clamp(EFX_Kernel_PickI(overrideDD, localBitDepth, frameworkActive, (int)texel5.z, EFX_KERNEL_BIT_DEPTH), 0, 4);
    return state;
}

// ---------------------------------------------------------------------------
// Centralized Adaptive Sampling state. Every adaptive-sampling consumer
// resolves the framework/local override contract through this one state so
// policy, target time, minimum budget and low-depth behavior cannot drift.
// ---------------------------------------------------------------------------
struct EFX_AdaptiveSamplingState
{
    bool enabled;
    int  policy;
    float targetFrameTimeMs;
    float minimumBudgetRatio;
    bool  skipLowDepthWeightColor;
    float skipLowDepthWeightThreshold;
};

EFX_AdaptiveSamplingState EFX_Kernel_AdaptiveSamplingState(bool overrideAdaptive,
    int localPolicy, float localTargetFrameTimeMs, float localMinimumBudgetRatio,
    float localSkipLowDepthWeightThreshold, bool frameworkActive,
    float4 texel6, float4 texel9)
{
    EFX_AdaptiveSamplingState state;
    state.policy = overrideAdaptive
                 ? clamp(localPolicy, 0, 3)
                 : (frameworkActive && texel6.y > 0.5 ? clamp((int)texel6.z, 0, 3) : 0);
    state.enabled = state.policy != 0;
    state.targetFrameTimeMs = overrideAdaptive || !frameworkActive
                            ? max(localTargetFrameTimeMs, 1.0)
                            : max(texel6.w, 1.0);
    state.minimumBudgetRatio = overrideAdaptive || !frameworkActive
                             ? clamp(localMinimumBudgetRatio, 0.25, 1.0)
                             : clamp(texel9.y, 0.25, 1.0);
    state.skipLowDepthWeightThreshold = overrideAdaptive || !frameworkActive
                                      ? max(localSkipLowDepthWeightThreshold, 0.0)
                                      : (texel9.z > 0.5 ? 0.02 : 0.0);
    state.skipLowDepthWeightColor = state.skipLowDepthWeightThreshold > 0.0;
    return state;
}

// ---------------------------------------------------------------------------
// Centralized Film Grain state. Every EchelonFX effect resolves its entire
// effective Film Grain configuration through this one call (single source of
// truth; no effect keeps its own copy of the resolution logic), exactly like
// the Debanding & Dithering state above. The framework publishes the global
// Film Grain group into control texel 10 (enable, implementation, amount, size)
// and texel 11 (anchor, shadow reach, highlight reach, color decorrelation);
// its own full-screen FilmGrain pass applies that global configuration to the
// whole frame. A per-effect "Override Film Grain" toggle routes to the effect's
// own controls instead, and the resolved state is then applied by
// EFX_Kernel_FilmGrainDelta restricted to the effect's own region - mirroring
// the Override Chromatic Aberration contract. When the framework is not
// running the shipped pre-feature defaults apply (grain off).
// ---------------------------------------------------------------------------
struct EFX_GrainState
{
    bool  enable;          // resolved master enable (framework group; informational for local-override consumers)
    int   implementation;  // 0 None, 1 Emulsion, 2 Digital Sensor, 3 Energy Conservative,
                           // 4 Rotated Perlin, 5 Gaussian Multiplicative, 6 Density Perlin,
                           // 7 Quantized Halide, 8 Simplex Gradient
    float amount;          // resolved Film Grain Amount in [0,1]
    float size;            // resolved Film Grain Size in pixels
    float anchor;          // resolved Grain Anchor (luma the response is centered on)
    float shadowReach;     // resolved Grain Shadow Reach
    float highlightReach;  // resolved Grain Highlight Reach
    float decorrelation;   // resolved Grain Color Decorrelation in [0,1]
};

EFX_GrainState EFX_Kernel_GrainState(bool overrideGrain, int localImplementation, float localAmount,
                                     float localSize, float localAnchor, float localShadowReach,
                                     float localHighlightReach, float localDecorrelation,
                                     bool frameworkActive, float4 texel10, float4 texel11)
{
    EFX_GrainState state;
    state.enable          = overrideGrain ? true
                          : (frameworkActive ? texel10.x > 0.5 : EFX_KERNEL_GRAIN_ENABLE);
    state.implementation  = EFX_Kernel_PickI(overrideGrain, localImplementation, frameworkActive, (int)texel10.y, EFX_KERNEL_GRAIN_IMPLEMENTATION);
    state.amount          = EFX_Kernel_PickF(overrideGrain, localAmount, frameworkActive, texel10.z, EFX_KERNEL_GRAIN_AMOUNT);
    state.size            = EFX_Kernel_PickF(overrideGrain, localSize, frameworkActive, texel10.w, EFX_KERNEL_GRAIN_SIZE);
    state.anchor          = EFX_Kernel_PickF(overrideGrain, localAnchor, frameworkActive, texel11.x, EFX_KERNEL_GRAIN_ANCHOR);
    state.shadowReach     = EFX_Kernel_PickF(overrideGrain, localShadowReach, frameworkActive, texel11.y, EFX_KERNEL_GRAIN_SHADOW_REACH);
    state.highlightReach  = EFX_Kernel_PickF(overrideGrain, localHighlightReach, frameworkActive, texel11.z, EFX_KERNEL_GRAIN_HIGHLIGHT_REACH);
    state.decorrelation   = EFX_Kernel_PickF(overrideGrain, localDecorrelation, frameworkActive, texel11.w, EFX_KERNEL_GRAIN_DECORRELATION);
    return state;
}

// Local film-grain application for the per-effect Override Film Grain contract.
// Returns the grain delta to add to the effect's raw layer; exactly zero when
// the override is off (the framework's own full-screen FilmGrain pass already
// covers the frame - a second global application would double the grain), when
// an effect-specific diagnostic view (6 and above) is selected, or when the
// resolved
// implementation/amount is inert (EFX_Grain_Apply bypasses before any hash).
// The delta is scaled by the effect's presence factor so the local grain rides
// exactly the areas where the effect actively contributes.
float3 EFX_Kernel_FilmGrainDelta(bool overrideGrain, EFX_GrainState state, float2 pixelPos,
                                 float3 grainColor, float presence, float timerSeconds, int debugMode)
{
    // The presence guard is inside the shared helper (not just at consumer
    // call sites) so every consumer gets the lazy synthesis skip for free:
    // at presence <= 0 the return is provably exactly 0 (delta * saturate(0),
    // and every grain implementation is finite - the Box-Muller / quasi-HDR
    // helpers floor their denominators), so the hash/noise evaluation itself
    // is skipped instead of running and being multiplied by zero
    // (bit-identical output; the majority of most frames never pays it).
    if (!overrideGrain || debugMode >= 6 || presence <= 0.0)
        return 0.0.xxx;
    float3 delta = EFX_Grain_Apply(pixelPos, grainColor, state.implementation, state.amount, state.size,
                                   state.anchor, state.shadowReach, state.highlightReach,
                                   state.decorrelation, timerSeconds);
    return delta * saturate(presence);
}

// Shared Debanding & Dithering diagnostics. The three views append
// to every integrating effect's Debug selector after its own effect-specific
// diagnostics (debugBase = 6 + the effect's own diagnostic count). They reuse
// the exact helpers the processing stage uses, so the diagnostics always show
// what the system actually does:
//  debugBase + 0 Banding Detection      - the acceptance evidence of the
//        debanding neighborhood at the resolved threshold (green over a dimmed
//        image; continuous green marks flat, banding-suspect regions),
//        computed on demand so the threshold can be tuned before enabling.
//  debugBase + 1 Debanding Contribution - signed (processed - composite) x 4
//        around mid gray: exactly what the shared system added.
//  debugBase + 2 Dithering Signal       - the dither offset that would be/
//        is applied, amplified x 8 around mid gray, showing the pattern and
//        its effective amplitude at the resolved bit depth and strength.
float4 EFX_Kernel_DebandDitherDebug(float4 composite, float2 uv, float2 pixelPos,
                                    EFX_DebandDitherState state, int view)
{
    int resolvedBits = EFX_Dither_ResolvedBitDepth(state.bitDepth);
    if (view == 0)
    {
        // Banding acceptance map: recompute the neighborhood acceptance at the
        // resolved threshold without modifying the image, through the exact
        // shared helper the filter uses (the diagnostic can never drift from
        // what the debanding stage actually accepts). Shown at the tier's own
        // geometry (radiusScale 1.0), which is exactly the first pass the
        // filter applies; Advanced's second pass re-runs the same acceptance
        // at a doubled radius (see EFX_Deband_Apply).
        float3 dimmed = composite.rgb * 0.35;
        float3 acceptedSum;
        float acceptedWeight;
        int totalTaps;
        EFX_Deband_NeighborhoodWeights(composite.rgb, uv, pixelPos, state.sampling,
                                       1.0, max(state.debandThreshold, 0.0), resolvedBits,
                                       acceptedSum, acceptedWeight, totalTaps);
        float evidence = saturate(acceptedWeight / (float)totalTaps);
        return float4(dimmed + float3(0.0, 0.65, 0.0) * evidence, 1.0);
    }
    if (view == 2)
    {
        // Dithering signal: the bounded perturbation itself (what the dither
        // stage adds at the resolved strength and bit depth), amplified x 8.
        float pattern = EFX_Dither_Pattern(pixelPos, max(state.ditherMode, 1));
        float amplitude = saturate(state.ditherStrength) * EFX_Dither_LSB(resolvedBits);
        float offset = (pattern - 0.5) * amplitude;
        return float4(saturate(0.5.xxx + offset * 8.0), 1.0);
    }
    // Debanding Contribution (view 1) with both systems off: the shared system
    // adds exactly nothing, and the documented form of this view is the signed
    // delta around mid gray - the same flat mid-gray the enabled path renders
    // when the deband contribution is zero.
    if (view == 1)
        return float4(0.5.xxx, composite.a);
    return composite;
}

// The single Debanding & Dithering application point shared by every
// effect composite. Order inside the stage: debanding first (reconstruct
// quantized gradients), dithering last (mask residual quantization at the
// resolved output bit depth) - so dithering is the final operation before the
// quantizing back-buffer write and no subsequent framework system reprocesses
// it. Debanding routes through EFX_Deband_Apply, whose mode contract is
// Standard = one neighborhood pass and Advanced = a second pass at a doubled
// radius. When both systems are Off and no deband diagnostic view is active
// the stage returns the input unchanged before touching any sampler,
// preserving the pre-feature cost exactly. debugMode/debugBase route the
// three shared diagnostic views described above.
float4 EFX_Kernel_DebandDither(float4 composite, float2 uv, float2 pixelPos,
                               EFX_DebandDitherState state, int debugMode, int debugBase)
{
    if (state.debandMode <= 0 && state.ditherMode <= 0)
    {
        if (debugMode >= debugBase && debugMode <= debugBase + 2)
            return EFX_Kernel_DebandDitherDebug(composite, uv, pixelPos, state, debugMode - debugBase);
        return composite;
    }
    if (debugMode == debugBase)
        return EFX_Kernel_DebandDitherDebug(composite, uv, pixelPos, state, 0);
    if (debugMode == debugBase + 2)
        return EFX_Kernel_DebandDitherDebug(composite, uv, pixelPos, state, 2);

    float3 color = composite.rgb;
    // Hoisted once: EFX_Dither_ResolvedBitDepth is a pure cascade of if-
    // returns over a uniform-derived int (same input => same result), reused
    // by the deband apply (debug view 1 + main path) and the dither
    // amplitude. The compiler likely CSEs the two calls anyway, but the
    // source-level hoist makes the single-evaluation intent unambiguous.
    int resolvedBits = EFX_Dither_ResolvedBitDepth(state.bitDepth);
    if (debugMode == debugBase + 1)
    {
        // Debanding Contribution diagnostic: process unchanged, then show the
        // signed delta against the composite input. Routes through the same
        // mode-level entry point as the processing path, so Advanced shows
        // its full two-pass contribution.
        float3 processed = EFX_Deband_Apply(color, uv, pixelPos, state.debandMode, state.sampling,
                                            state.debandStrength, state.debandThreshold,
                                            resolvedBits);
        return float4(saturate(0.5.xxx + (processed - composite.rgb) * 4.0), composite.a);
    }
    color = EFX_Deband_Apply(color, uv, pixelPos, state.debandMode, state.sampling,
                             state.debandStrength, state.debandThreshold,
                             resolvedBits);
    if (state.ditherMode > 0 && state.ditherStrength > 0.0)
    {
        float amplitude = saturate(state.ditherStrength) * EFX_Dither_LSB(resolvedBits);
        color += (EFX_Dither_Pattern(pixelPos, state.ditherMode) - 0.5) * amplitude;
    }
    return float4(color, composite.a);
}

// ---------------------------------------------------------------------------
// Shared Ray Tracing global state. Every ray-tracing / ray-marching
// implementation resolves its effective RT enable and the shared RT parameters
// (Ray Length, Camera FOV, Temporal Jitter, Jitter Pattern, Ray Spread,
// Scatter, Dispersion) through this one call. The per-effect "Override Ray
// Tracing" toggle implicitly enables RT for that effect regardless of the
// framework's global toggle (the local "Enable Ray Tracing" toggle is retired
// - the override IS the enable). When the override is off, the framework's
// global toggle (texel 7.x) governs. The shared parameters are always
// inherited from the framework (texels 7-8) when it is running, falling back
// to the per-effect local RT parameter values otherwise.
// ---------------------------------------------------------------------------
struct EFX_RTGlobalState
{
    bool  enabled;        // resolved: overrideRT || (frameworkActive && globalRTEnable)
    float rayLength;      // shared ray march reach multiplier
    float cameraFov;      // shared camera vertical FOV (degrees, aspect-corrected)
    bool  temporalJitter; // shared stochastic decorrelation toggle
    int   jitterPattern;  // shared phase source (0 = IGN, 1 = Blue Noise)
};

// Local-RT-params overload: the per-effect "Override Ray Tracing" toggle
// (overrideRT) controls the parameter SOURCE, not just the enable. When
// overrideRT is true, the resolver returns the effect's own local RT
// parameter values (the EFX_<prefix>RT* uniforms the effect declares); when
// false, it returns the framework's shared texel 7-8 values. The enable
// verdict follows the same rule (overrideRT forces enable on; otherwise the
// framework's global RT toggle on texel 7.x governs). When the framework is
// inactive the local values apply directly with enable = overrideRT (so the
// effect's own Override Ray Tracing toggle is still honored in standalone
// operation).
EFX_RTGlobalState EFX_Kernel_RTState(
    bool overrideRT, bool frameworkActive, float4 texel7, float4 texel8,
    float localRayLength,
    float localCameraFov, bool localTemporalJitter, int localJitterPattern)
{
    EFX_RTGlobalState s;
    if (frameworkActive)
    {
        s.enabled = overrideRT || texel7.x > 0.5;
        if (overrideRT) {
            s.rayLength = localRayLength;
            s.cameraFov = localCameraFov;
            s.temporalJitter = localTemporalJitter;
            s.jitterPattern = localJitterPattern;
        } else {
            s.rayLength = texel7.y;
            s.cameraFov = texel7.z;
            s.temporalJitter = texel7.w > 0.5;
            s.jitterPattern = clamp((int)texel8.x, 0, 1);
        }
    }
    else
    {
        s.enabled = overrideRT;
        s.rayLength = localRayLength;
        s.cameraFov = localCameraFov;
        s.temporalJitter = localTemporalJitter;
        s.jitterPattern = clamp(localJitterPattern, 0, 1);
    }
    return s;
}
