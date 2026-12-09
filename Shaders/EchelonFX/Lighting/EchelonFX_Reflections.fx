/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Reflections

Six screen-space reflection implementations behind one shared settings
contract, routed through the EchelonFX framework (motion vectors,
composite masking, depth state, temporal history, debanding & dithering
and debug views). Each core follows its own march methodology:
stride law, hit band, refinement and falloff.

=============================================================================*/

// ---------------------------------------------------------------------------
// Six screen-space reflection implementations behind one shared settings
// contract, routed through the EchelonFX framework (motion vectors,
// CompositeMasked, DepthState, TemporalHistory, DebandDither, Debug).
//
// Each core is a line-by-line port of its reference march. The ports exist to
// reproduce the reference *methodology* (stride law, hit band, refinement,
// falloff), not merely its shape, so every reference-derived expression below
// carries a comment naming the reference expression it came from.
//
// ---------------------------------------------------------------------------
// THE CANONICAL SPACE (one convention, stated once)
// ---------------------------------------------------------------------------
//   EFX_SSR_View:  +x right, +y up, +z = ReShade-normalized linearized depth
//                  (0 at the near plane, 1 at the far plane).
//                  x/y carry the reference projection's near/far lerp
//                  (ndc * tan * lerp(near/far, 1, depth)), i.e. the exact
//                  space the spatial reference and the adaptive-
//                  thickness reference march in.
//
//   Normal:        reconstructed by EFX_SSR_ReconstructNormal, which returns
//                  cross(ddx, ddy) with ddx = pR-pC and ddy = pB-pC (B is the
//                  +y texel). In this projection that vector points OUT of the
//                  surface TOWARD the camera (N.y > 0 on a floor).
//                  This is exactly the spatial reference's own convention.
//                  Consequence, and the single most important rule in this
//                  file: every reference expression written in the
//                  the exponential-stride / glossy-blend convention (their normals point AWAY from
//                  the camera) must have its normal-dependent dot products
//                  sign-corrected when it is ported here. Each such site below
//                  documents the substitution it applies.
//
//   Units:         depth comparisons are normalized; positions are normalized.
//                  Metric conversions happen ONLY through
//                  EFX_SSR_NormalizedToMetricDepth / EFX_SSR_MetricToNormalizedDepth
//                  (and EFX_SSR_OneMeterNormalized for the reference constants
//                  that mean "one metre"). No expression in this file scales by
//                  RESHADE_DEPTH_LINEARIZATION_FAR_PLANE outside those helpers.
//
// ---------------------------------------------------------------------------
// WHY THE PREVIOUS BUILD PRODUCED NO REFLECTIONS (defects found on review)
// ---------------------------------------------------------------------------
//  D1  Reach was the spatial reference's `min(9 * depth, 1 - depth)` applied to
//      ALL SIX cores. That is the stochastic reference's ray length. The adaptive-
//      thickness reference bounds the march by its own SSR_MAX_DIST, the exponential-
//      stride and glossy-blend references grow their stride
//      geometrically from a depth-scaled base and need the reach to follow the
//      stride, and the conservative DDA measures its reach in pixel-space
//      units. Truncating a geometric march at a linear reach means the late
//      (long) strides never happen: the exponential-stride and glossy-blend references stopped after a few
//      near-field steps and reported a miss over most of the frame.
//      FIX: `Ray Length` is now a per-implementation *scale*
//      (EFX_SSR_RayLength / 0.02, so the shipped 0.02 reproduces each
//      reference's own default exactly) fed to each core's native reach law.
//  D2  The exponential-stride reference's graze/fade term `saturate(1 - dot(-eyedir, normal))` was
//      ported verbatim although this file's normal points the other way. On a
//      floor - the receiver SSR exists for - the term evaluated to 0, so the
//      Exponential core's confidence was exactly 0 wherever it mattered.
//      FIX: the sign-corrected form `saturate(1 + dot(viewDir, normal))`.
//  D3  The glossy-blend reference ports as a mirror/hemisphere roughness blend (its own
//      lineage: the reference linearly blends the mirror direction with a uniform hemisphere
//      draw using a `pow(1 - (0.5cos(theta)+0.5), rsqrt(InvTonemapper(r)))`
//      it, which reads as a hard mirror plus noise instead of a glossy lobe.
//      FIX: the reference blend restored verbatim.
//  D4  The conservative DDA marched in the SSR view space but evaluated the
//      reference's hit test, which is written in the reference's own
//      pixel-scaled world (`(uv-0.5)*depth*BUFFER_SIZE`, z = depth * FAR). The
//      `distance(scenePos, behindWp)` term therefore mixed pixel-scaled x/y
//      with normalized z at a different scale, and the 320-factor thickness
//      window was compared against a differently-scaled number. The result was
//      the probe's 142-pixel mean miss distance and a stream of false hits.
//      FIX (superseded by the D10 rewrite, which found the deeper defect):
//      EFX_SSR_UVToPixelView / EFX_SSR_PixelViewToScreen reproduce the
//      reference world exactly - including its far-plane z - and the whole DDA
//      runs in it.
//  D5  The Linear core's acceptance band (`0.01 * z`) is thinner than its own
//      stride (`RayLength * 2z`), so on most receivers the ray steps clean over
//      the band. The reference has the same weakness, which is why the port
//      looked dead rather than wrong.
//      FIX: the reference band is kept and floored by the stride's own z
//      travel (`1.5x`), the same stride-consistency every other reference
//      implements natively. Documented deviation, methodology preserved.
//  D6  Surface Target Mode was evaluated in the shared setup only, so a
//      "Walls" selection still published a live region, still ran the spatial
//      filter and still wrote history on floors. The gate now multiplies the
//      returned result AND the stored region, so a rejected receiver costs no
//      march and leaves no history.
//  D7  The temporal branch tested `EFX_Motion_Published` alone. When the
//      provider is disabled it publishes the explicit invalid state, so this
//      was survivable, but the branch also consumed the *diagnostic-free*
//      payload as the "current" estimate while the diagnostic had already been
//      folded in on some paths.
//      FIX: current-frame radiance is captured before the resolve, the resolve
//      consumes exactly that value, and the blend is
//      `lerp(payload, history.rgb, history.a)` on the untouched current result.
//  D8  The gate previously conflated the combined horizontal mode (Floors +
//      Ceilings) with the no-gating All mode under one selector index, so the
//      UI could not express "both horizontal classes" without also disabling
//      gating entirely. FIX: the selector now exposes them as distinct entries
//      (index 0 = All / no gating, index 4 = Floors + Ceilings / both
//      horizontal classes gated), and the gate's early-out only short-circuits
//      index 0 (and any out-of-contract value), so index 4 falls through to the
//      floor + ceiling branch below.
//  D9  The Jitter Pattern control was documented as inert for the Exponential
//      core. Stratified jitter is a shared contract now: every core consumes
//      the shared phase, and the Exponential core keeps the reference's Bayer
//      term as an additional stride modulation (fused into one +/-0.5-amplitude
//      stride phase).
//  D10 The Conservative core was rebuilt complete. Its march direction was
//      imported from the canonical space with only y negated - dropping the
//      Jacobian's lateral scale (x * W/(2*tanH), y * H/(2*tanV), z * FAR,
//      ~1000x at 1440p/70deg) - and its pixel-view z was kept NORMALIZED
//      where the reference's is in FAR-PLANE UNITS, so every z-calibrated
//      constant (the 0.1 lift, the x320 thickness window, the +50
//      behind-clause, the screen-diagonal cap) was ~1000x off in meaning: the
//      windows degenerated to always-pass and every ray's projection collapsed
//      toward the screen centre - the reflections in unnatural positions.
//      FIX: the whole core now lives in the reference's own world
//      (EFX_SSR_UVToPixelView / EFX_SSR_PixelViewToScreen / 
//      EFX_SSR_PixelViewNormal, FOV-corrected so the space is exact metric
//      view space), the direction is built THERE (reflect of the position
//      vector about the pixel-view normal), and the reference's RTF prepass
//      (thickness-continuity walk + color-gradient roughness, RG8) feeds the
//      verbatim three-window hit test, the thin-surface pre-gate, the
//      roughness promotion and the composite's merging coefficients.
//  D11 The Stochastic core's dark shadowy patches on upper surfaces. Three
//      causes, all recent: (a) an unconditional hit-DISTANCE LOD sampled
//      mip-averaged colors for distant hits - exactly the receivers whose
//      rays travel far across the screen - feeding area-averaged dark radiance
//      into the reflection (REMOVED; the roughness cone is the physically
//      correct blur and stays opt-in); (b) the composite weight carried only
//      region x Fresnel, so a dark hit color REPLACED a bright receiver at
//      weight ~1 (the amplifier; fixed by D12); (c) the spatial filter gave
//      miss taps (radiance 0) their full depth weight, dragging sparse-hit
//      neighborhoods toward black (taps are now coverage-weighted). Also
//      fixed here: the temporal depthAtt ramp was inverted (far receivers got
//      the MAXIMUM history ceiling), and the filter's octahedral decode
//      expected [0,1]-biased input while the encoder emits [-1,1] (garbage
//      normal stops; now the shared EFX_RT_OctDecode).
//  D12 The conservation identity was documented but not implemented. The
//      comment derived lerp(src, spec/c, c) == src*(1-c) + spec with
//      c = saturate(|spec|); the code used c = region * fresnel, which is a
//      full-replacement lerp, not the additive identity - a dark reflection
//      could darken the receiver below its source value (impossible in every
//      reference of the family). FIX: the weight carries the layer's own
//      magnitude (c = saturate(peak(spec))) and `raw` is the peak-normalized
//      layer, completing the identity for all six implementations.
//
// ---------------------------------------------------------------------------
// SHARED SETTINGS (functional for all six implementations)
// ---------------------------------------------------------------------------
//   Implementation, Quality, Camera Field Of View (directly in the group),
//   Strength, Intensity, Ray Length, Roughness, Reflection Source,
//   Environment Color, Sky Fallback, Surface Target Mode, Surface Angle
//   Threshold, Filter Radius, Normal-Aware Filter - and, under the radio
//   sub-category headers: Surface Detail (Detail, Detail Radius, Normal
//   Sample Radius, Bent Normal Guidance), Trace March (Jitter Pattern, Stride
//   Jitter, Thickness Scale), Hit Response (Source Brightness Limit,
//   Reflection Brightness Threshold, Confidence Threshold, Geometry Edge
//   Masking, Roughness Cone Tracing), Material Response (Reflection
//   Exponent, Override Base Reflectivity, Base Reflectivity), Advanced
//   (Reflection Motion Fade, Surface Roughness), plus Adaptive Sampling,
//   Motion Vectors, Blending, Depth Buffer, Debanding & Dithering, Debug.
//
//   Every one of those is consumed by the shared setup / composite, so the
//   general controls sit directly in the main Reflections group and the
//   implementation-specific machinery is filed under the sub-category
//   headers. The per-implementation F0 table in the composite reproduces each
//   reference's own reflectivity (and the per-lineage roughness compensation
//   reproduces each reference's own mirror default).
//
// Reference shaders (march cores ported line-for-line, each follows its
// respective screen-space ray-march lineage):
//   Exponential Trace SSR    - the exponential-stride lineage
//   Adaptive Thickness SSR   - the adaptive-thickness lineage
//   Linear Trace SSR         - the linear-trace lineage
//   Stochastic SSR           - the stochastic lineage
//   Glossy Blend SSR         - the glossy-blend lineage
//   Conservative DDA SSR    - the conservative-DDA lineage
//
//   The structural adaptations are the EchelonFX pass convention (the
//   Conservative core's RTF prepass, then Estimate -> Composite -> Store) and
//   the framework substitutions: the references' private flow/confidence
//   textures become the published motion-vector contract and their inline
//   temporal blends become the shared EFX_RT_TemporalHistory resolve.
// ===========================================================================


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_ChromaticAberration.fxh"
#include "../Core/EchelonFX_RayTracing.fxh"
#include "../Core/EchelonFX_RayTracingTemporal.fxh"

// ---------------------------------------------------------------------------
// Resources.
//   EFX_SSR_Temporal     : per-frame handoff. RGB = resolved radiance,
//                          A = resolved region factor.
//   EFX_SSR_HitNormals   : MRT second target, octahedral trace normals for the
//                          normal-aware spatial filter (RG16F).
//   EFX_SSR_RTF          : the Conservative core's per-pixel thickness /
//                          roughness prepass (RG8), written by the technique's
//                          first pass (the reference's PS_RTFS).
//   EchelonFX_ReflectionHistory : the shared frame-tagged accumulation declared
//                          once in EchelonFX_RayTracing.fxh so the GI
//                          multi-bounce reader can consume it.
// Neither payload texture may be pooled: contents are reused across frames.
// ---------------------------------------------------------------------------
texture2D EFX_SSR_Temporal < pooled = false; > { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
sampler2D EFX_SSR_TemporalPoint { Texture = EFX_SSR_Temporal; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

texture2D EFX_SSR_HitNormals < pooled = false; > { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RG16F; };
sampler2D EFX_SSR_HitNormalsPoint { Texture = EFX_SSR_HitNormals; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

// The conservative-DDA reference's RTF prepass target (its RTFTex): R = the
// thickness-continuity walk output [0,1], G = the color-gradient roughness
// [0,1]. Written by the technique's first pass, sampled by the march at every
// step (its drtf) and by the composite (its merging coefficients). RG8
// carries both channels at a quarter of the RGBA16F payload cost. Never
// pooled (contents are consumed within the same frame but declared for the
// technique's lifetime).
texture2D EFX_SSR_RTF < pooled = false; > { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RG8; };
sampler2D EFX_SSR_RTFPoint { Texture = EFX_SSR_RTF; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };


// ===========================================================================
// Reflections group. Always visible as the technique's primary group
// (: the former 'Override Base Reflectivity' category toggle is
// removed - Base Reflectivity (F0) is a plain always-active setting shared
// by every implementation). Implementation and Quality keep their primary
// positions; the remaining settings are filed under the radio sub-category
// headers (Composite Response, Ray Tracing, Surfaces, Surface Detail,
// Hit Response).
// ===========================================================================

uniform int EFX_SSR_Implementation <
    ui_category = "Reflections"; ui_label = "Implementation"; ui_type = "combo";
    ui_items = "Stochastic SSR\0Adaptive Thickness SSR\0Linear Trace SSR\0Exponential Trace SSR\0Glossy Blend SSR\0Hi-Z Conservative SSR\0";
    ui_tooltip = "The reflection estimator.\nStochastic SSR: jittered mirror march, two-band dynamic thickness, bisection refinement, mirror reflectivity.\nAdaptive Thickness SSR: K-space UV march, grazing-compensated adaptive thickness, joint UV/K bisection, dielectric reflectivity.\nLinear Trace SSR: minimal constant linear mirror march with a stride-consistent band, first hit wins.\nExponential Trace SSR: exponentially growing stride with loop-reset refinement and a grazing-angle fade.\nGlossy Blend SSR: mirror/hemisphere roughness blend, exponential stride, meter-accurate hit band.\nHi-Z Conservative SSR: standalone direct-depth conservative DDA in a pixel-scaled view space (z in far-plane units, FOV-corrected): 0.1 lift, first-sample bounce, snapped cell-crossing steps, a three-window thickness hit test fed by a per-pixel thickness/roughness prepass, before-behind restoration, roughness promotion and the still-going-into-the-scene fallback. It reads the depth buffer directly and does not require an Ambient Occlusion Hi-Z pyramid.\nAll six consume the identical shared settings.";
 ui_category_closed = 1;> = 0;

uniform int EFX_SSR_Quality <
    ui_category = "Reflections"; ui_label = "Quality"; ui_type = "combo";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip = "Ray Resolution (march steps) and Hit Refinement (bisection iterations) per tier: Stochastic 16/32/48/64 steps with 2/4/4/4 refinements; Adaptive Thickness 12/32/64/128 steps with 2; Linear Trace 16/32/32/32 steps with a 4-iteration crossing bisection added at Quality and Ultra; Exponential 12/20/28/36 steps with 2/3/4/4 refinements; Glossy Blend 17/65/161/321 steps with a tier-dependent stride growth (2.0/1.14/1.045/1.02); Hi-Z Conservative 128/256/384/512 cell crossings. Too few steps causes banded stripes on magnified reflections. Global follows the Framework quality.";
> = 1;

uniform int EFX_SSR_CompositeResponseHeader < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections: Composite Response"; ui_tooltip = "Section label, not a functional control: the settings below shape the composite response - blend strength, hit brightness and the shared Schlick reflectivity pair (Base Reflectivity and its angle falloff). This header is inert and has no effect on the image."; > = 0;

uniform float EFX_SSR_Strength < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_tooltip = "Reflection blend strength (the composite opacity on the reflection layer). 0 = neutral (skips all work). 1 = the default blend; up to 2 for more pronounced reflections.";
> = 1.0;

uniform float EFX_SSR_Intensity < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05;
    ui_tooltip = "Reflection brightness multiplier on the hit color (applied in the composite). 1 = natural; up to 4 for HDR-strength reflections.";
> = 1.0;

uniform float EFX_SSR_FresnelExponent < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Reflection Exponent"; ui_min = 1.0; ui_max = 10.0; ui_step = 0.1;
    ui_tooltip = "Schlick angle-falloff power applied in the composite. 5 is the physical value and the default; higher values restrict reflections to very flat grazing angles, lower values spread them across the surface. Glossy Blend uses a roughness-lerped exponent (lerp(4, 0, roughness)) instead of this value, so rough glossy surfaces keep full-strength Fresnel.";
> = 5.0;

uniform float EFX_SSR_F0 < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Base Reflectivity (F0)"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005;
    ui_tooltip = "Normal-incidence reflectivity of the Schlick term shared by every implementation. 0.04 is the dielectric default. Typical values: Stochastic SSR 1.0 (mirror), Adaptive Thickness SSR 0.5 (dielectric), Exponential Trace SSR 0.04, Glossy Blend SSR 0.05. Linear Trace and Hi-Z Conservative SSR combine their own core falloff with this Schlick term, so lower the value if they read too reflective.";
> = 0.04;

uniform int EFX_SSR_RayMarchingHeader < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections: Ray Tracing"; ui_tooltip = "Section label, not a functional control: the settings below configure the march machinery itself - ray reach, the view reconstruction, the per-pixel noise pattern, the stride phase and every implementation's acceptance band. This header is inert and has no effect on the image."; > = 0;

uniform float EFX_SSR_RayLength < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Ray Length"; ui_min = 0.001; ui_max = 0.2; ui_step = 0.001;
    ui_tooltip = "March reach scale (0.02, the default, is each implementation's calibrated reach). Each implementation applies it to its own reach law: Stochastic a depth-scaled length, Adaptive Thickness a 4.0 span bounded only by the screen exit, Linear Trace the perspective step size, Exponential and Glossy Blend the stride base, Hi-Z Conservative the screen-diagonal march cap. Higher reaches further in every implementation.";
> = 0.02;

uniform float EFX_SSR_FieldOfView < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Camera Field Of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0;
    ui_tooltip = "The game's field of view in degrees, in the convention selected by 'Field Of View Axis' below. This number decides the entire reconstructed world, so it is the single most important setting here: too small and every reflection is pulled toward the screen centre (a floor's reflection of the room collapses to a point instead of spreading into the distance), too large and it spreads past the geometry. Games advertise either a horizontal or a vertical FOV, which is why entering a game's advertised '90' as a vertical value warps everything - pick the matching axis instead of converting by hand.";
> = 75.0;
// (The FOV default aligns with the suite-wide 75 degrees the GI / AO /
// Virtual Lights cameras and the framework's global FOV use: the former
// 70 reconstructed a different world than the sibling effects whenever
// both ran, unless the user aligned every dial by hand.)

uniform int EFX_SSR_FieldOfViewAxis <
    ui_category = "Reflections"; ui_label = "Field Of View Axis"; ui_type = "combo";
    ui_items = "Vertical\0Horizontal\0";
    ui_tooltip = "Which axis 'Camera Field Of View' describes. Vertical (default) suits Stochastic, Adaptive Thickness, Exponential Trace and Glossy Blend; Horizontal suits Linear Trace and matches what most games advertise. Selecting the right one is what makes the FOV enterable directly: the effect converts internally with tan(vertical/2) = tan(horizontal/2) / aspect.";
> = 0;

uniform float EFX_SSR_Roughness < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Roughness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "Ray-direction scatter, consumed by every implementation through its own mechanism: Stochastic and Adaptive Thickness jitter the reflection normal, Linear Trace applies a light direction jitter, Exponential raises its stride jitter amount, Glossy Blend drives the mirror/hemisphere blend exponent, Hi-Z Conservative adds a bounded lobe jitter. The mirror-only implementations (Adaptive Thickness, Linear Trace, Exponential, Hi-Z Conservative) compensate the shared 0.1 default, so a fresh install renders a pure mirror; raising Roughness above 0.1 scatters those four. 0 = smooth mirror. Presets are not portable across implementations because of these semantic differences.";
> = 0.1;

uniform float EFX_SSR_LobeRoughness < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Lobe Roughness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "Lobe roughness for Glossy Blend SSR (impl 4). At 0 the shared Roughness slider defines the lobe; above 0 this value overrides the lobe shape for Glossy Blend only, while other implementations keep using Roughness.";
> = 0.0;

uniform int EFX_SSR_JitterPattern <
    ui_category = "Reflections"; ui_label = "Jitter Pattern"; ui_type = "combo";
    ui_items = "Interleaved Gradient\0Blue Noise\0";
    ui_tooltip = "The stochastic per-pixel phase source. Interleaved Gradient is a procedural hash (zero texture fetches). Blue Noise sources the phase from the framework's shared blue-noise dither tile: the residual sampling error concentrates at high spatial frequencies, where the temporal resolve averages it out fastest. One tile fetch per pixel. Consumed by all six implementations (the Exponential core additionally keeps a Bayer term as a stride modulation).";
> = 0;

uniform float EFX_SSR_StrideJitter < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Stride Jitter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Amplitude of the per-pixel march-phase jitter, as a fraction of each implementation's own amplitude. 1 (default) is the full amplitude. The Stochastic core jitters its start offset and per-step advance with it while Temporal Accumulation is on (a history is what averages it; with accumulation off that core holds its phase at the midpoint regardless, so the control cannot reintroduce grain). The Adaptive Thickness core jitters its K-space start phase with it, frame-stable. 0 holds every phase at its midpoint - the deterministic equal-stride march.";
> = 1.0;

uniform float EFX_SSR_ThicknessScale < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Thickness Scale"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05;
    ui_tooltip = "Multiplier on EVERY implementation's own acceptance band: Stochastic's dynamic thickness, Adaptive Thickness' thickness threshold, Linear Trace's depth thickness, Exponential's accept range, Glossy Blend's ray depth and Hi-Z Conservative's prepass-fed thickness window. 1 (default) is each implementation's calibrated value. Lower it to reject rays that pass behind thin geometry (fewer false reflections at silhouettes, more misses); raise it where reflections vanish on objects with real depth. This is the single most direct control over false hits and the light bleed they carry.";
> = 1.0;

uniform int EFX_SSR_SurfaceGroupHeader < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections: Surfaces"; ui_tooltip = "Section label, not a functional control: the settings below decide which surfaces reflect (the orientation gating), where the reflection color comes from and what missed rays are filled with. This header is inert and has no effect on the image."; > = 0;

uniform int EFX_SSR_SurfaceTarget <
    ui_category = "Reflections"; ui_label = "Surface Target Mode"; ui_type = "combo";
    ui_items = "All\0Floors\0Walls\0Ceilings\0Floors + Ceilings\0";
    ui_tooltip = "Receiver orientation gating, applied identically to all six implementations: the gate resolves once in the shared setup and folds into the published region, so it costs one comparison per core, a rejected receiver traces nothing, publishes a closed region and leaves no history. Approximated as a narrow ramp about the threshold instead of a hard step, so a receiver curving through the threshold (a floor-to-wall fillet, the rim of a bowl) fades instead of showing a seam; exact at the poles. All = no gating (default). Y-up: floors = normal.y > threshold, ceilings = normal.y < -threshold, walls = the remainder of the domain, Floors + Ceilings = both horizontal classes.";
> = 0;

uniform float EFX_SSR_SurfaceAngle < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Surface Angle Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "The |normal.y| orientation band separating floors/walls/ceilings for the Surface Target Mode. 0.5 = the default. Only effective when Surface Target Mode is not All.";
> = 0.5;

uniform int EFX_SSR_ReflectionSource <
    ui_category = "Reflections"; ui_label = "Reflection Source"; ui_type = "combo";
    ui_items = "Current Frame (reference)\0Pristine Frame\0";
    ui_tooltip = "Which image the reflection samples.\nCurrent Frame is the consistent choice: the reflected world is the scene as it has been rendered, including any AO or SSGI the suite applied before this effect, so a reflection can never be brighter than its surroundings.\nPristine Frame samples the framework's pre-effect capture instead - a cleaner reflection with no AO or SSGI in it, which also means the reflection no longer matches the shaded frame around it and reads as a brighter, isolated patch. Use it only to inspect the trace in isolation.";
> = 0;

uniform float3 EFX_SSR_EnvironmentColor <
    ui_category = "Reflections"; ui_label = "Environment Color"; ui_type = "color";
    ui_tooltip = "Environment fill for rays that exhausted their budget or left the screen frustum: instead of a black hole on the reflective surface, the miss composites this color, shaped by the same Fresnel, Intensity and depth fade as a confirmed hit. Black (the default) keeps the no-fill behavior.";
> = float3(0.0, 0.0, 0.0);

uniform int EFX_SSR_SkyFallback <
    ui_category = "Reflections"; ui_label = "Sky Fallback"; ui_type = "combo";
    ui_items = "Off\0Pristine Frame\0Environment Color\0";
    ui_tooltip = "Fill for rays that exit the frame pointing upward (applied to every implementation). Off keeps the miss unfilled (the environment term alone). Pristine Frame projects the ray into the framework-captured pristine pre-effect frame and fetches the sky there. Environment Color fills the miss with the Environment Color setting instead - a constant fill for scenes whose fallback projection lands on no usable sky pixels. All modes share an adaptive distance, the out-of-projection rejection (an out-of-range fallback is simply not taken) and the grazing-angle Fresnel fade; a fallback can never exceed a real hit.";
> = 0;

uniform int EFX_SSR_SurfaceDetailHeader2 < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections: Surface Detail"; ui_tooltip = "Section label, not a functional control: the settings below configure the reconstructed surface the rays bounce off - micro-detail, the reconstruction baseline, the spatial filter and the rough-lobe guidance. This header is inert and has no effect on the image."; > = 0;

uniform float EFX_SSR_Detail < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Detail"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_tooltip = "Detail perturbs the traced normal with backbuffer luma gradients before the march, so reflections follow surface micro-detail. 0 (the default) traces the geometric normal only.\nWhy it is off by default: the gradient is taken from the FRAME, which in this suite already carries everything upstream of this effect, and its per-pixel variation feeds straight into the ray direction - so every notch of Detail adds reflection shimmer that no temporal resolve can remove while accumulation is off. Raise it for a reflective floor that needs texture in its reflection, and expect to trade clarity for detail. Cross-effect dependency: the gradient is taken from the live frame which carries everything upstream of this effect. For deterministic behavior independent of effect ordering, set 'Detail Frame Source' below to Pristine Frame, which samples the framework-captured pristine pre-effect frame instead.";
> = 0.0;

uniform int EFX_SSR_UsePristineFrame <
    ui_category = "Reflections"; ui_label = "Detail Frame Source"; ui_type = "combo";
    ui_items = "Current Frame\0Pristine Frame\0";
    ui_tooltip = "Which frame the Detail control's luma gradients are computed from. Current Frame samples the live back buffer (the default). Pristine Frame reads the framework-captured pristine pre-effect frame while the framework is running, which makes the Detail response deterministic regardless of which EchelonFX effects are ordered upstream; with the framework off the live frame is sampled.";
> = 0;

uniform float EFX_SSR_DetailRadius < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Detail Radius"; ui_min = 1.0; ui_max = 8.0; ui_step = 0.5;
    ui_tooltip = "Tap spacing, in pixels, of the luma gradient Detail uses. 1 is the one-pixel gradient (maximum detail, maximum shimmer); widening it low-passes the gradient so the bump reflects broader surface shape instead of per-pixel noise. No effect while Detail is 0.";
> = 1.0;

uniform float EFX_SSR_NormalRadius < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Normal Sample Radius"; ui_min = 1.0; ui_max = 4.0; ui_step = 0.25;
    ui_tooltip = "Spacing, in pixels, of the depth differences the traced normal is reconstructed from. 1.0 reproduces the one-pixel reconstruction; higher values widen the baseline, which stabilises the normal on grazing surfaces (floors seen at a shallow angle) where a one-pixel difference sits on the noise floor of the depth buffer and flips the derived orientation frame to frame. That instability is visible as reflections that shift or warp as the camera moves, and it is why several screen-space reflection implementations smooth or dilate their normals by default. Zero extra fetches: the four neighbour taps are taken either way.";
> = 2.0;

uniform float EFX_SSR_NormalAwareFilter < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Normal-Aware Filter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Adds a normal-agreement edge stop to the composite's spatial filter, fed by the estimate pass's stored trace normals (its MRT second target): catches creases and corners where depth is continuous but orientation changes, so rough-reflection noise smooths without bleeding across the crease. 0 (the default) keeps the depth+color bilateral; 1 applies the full normal stop. Active while the Roughness-driven spatial filter runs, for every implementation.";
> = 0.0;

uniform float EFX_SSR_FilterRadius < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Filter Radius"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_tooltip = "Radius, in pixels, of the roughness-driven spatial filter, applied to every implementation. 0 (the default) contributes no radius of its own - the kernel then follows Roughness alone (no filter and no cost at Roughness 0). Raise it to trade detail for a smoother rough reflection - the taps are a rotated eight-point ring, so a low radius smooths without leaving a lattice pattern.";
> = 0.0;

uniform float EFX_SSR_BentNormalBias < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Bent Normal Guidance"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Reorients rough reflection lobes toward the least-occluded direction (the shared Lighting-family bent-normal bus, published by the Ambient Occlusion effect's GTAO implementations): the trace normal blends toward the bent normal proportionally to roughness, so rough lobes sample unoccluded space instead of tracing rays their own geometry blocks. Requires 'EchelonFX | Ambient Occlusion' enabled with a GTAO implementation; a stale bus keeps the unmodified trace normal. 0 (the default) has no effect.";
> = 0.0;

uniform float EFX_SSR_SpecularOcclusion < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Specular Occlusion"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Energy compensation (the shared SpecularOcclusion foundation, the Horvath bent-cone visibility model): the traced hit radiance is dimmed by the visibility fraction of the reflection lobe against the shared bent-normal bus, so geometry the lobe cannot see (an occluding wall in front of the mirror direction) no longer returns full-strength reflections its own surface blocks - the energy law is exact at the poles (a smooth mirror lobe keeps full energy, a fully rough lobe occludes completely, and a bent normal folded below the view hemisphere clamps to zero). Composes with Bent Normal Guidance (which reorients the lobe; this attenuates it). Requires 'EchelonFX | Ambient Occlusion' publishing bent normals; a stale bus safely keeps the unoccluded term. 0 (the default) has no effect.";
> = 0.0;

uniform float EFX_SSR_SurfaceRoughness < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Surface Roughness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Normal-based surface roughness modulation: uses the receiver normal's facing angle to distinguish between sharp reflections on smooth surfaces (camera-facing normals) and blurred light-bounce on rough surfaces (grazing-angle normals). 0 (the default) applies the Roughness control uniformly; higher values progressively blur reflections at grazing angles where real rough surfaces scatter light more, producing physically-plausible reflection softening on angled surfaces while keeping camera-facing reflections sharp.";
> = 0.0;

uniform int EFX_SSR_HitResponseGroupHeader < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections: Hit Response"; ui_tooltip = "Section label, not a functional control: the settings below gate which hits are kept and how bright their source may be - luminance bounds, confidence and edge gating, the cone-traced mip path and the motion fade. This header is inert and has no effect on the image."; > = 0;

uniform float EFX_SSR_SourceClamp < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Source Brightness Limit"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.25;
    ui_tooltip = "Bounds the reflected sample's luminance to this multiple of the receiving surface's own. 0 (default) is off.\nThis is the direct control over colour and luminance bleed: a reflection of something far brighter than the surface it lands on - a window, an emitter, a region the upstream AO/SSGI stage left bright - otherwise carries that brightness (and its colour) across the receiver, and raising Intensity multiplies it. A value of 1-2 keeps reflections plausible without changing their structure.";
> = 0.0;

uniform float EFX_SSR_ReflectionThreshold < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Reflection Brightness Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "Pixel brightness threshold controlling which source pixels are eligible to be reflected. Only source pixels whose luminance exceeds this threshold contribute fully. 0 (the default) reflects all pixels; higher values dim sub-threshold hits toward zero, and through the conservation composite a dimmed hit carries proportionally little blend weight, so dark sources fade out of the reflection gracefully (only bright sources - windows, lights, bright surfaces - remain), reducing noise and improving reflection clarity on bright-source reflections.";
> = 0.0;

uniform float EFX_SSR_ConfidenceThreshold < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Discards a hit whose per-implementation confidence (distance fade, edge fade, grazing fade, screen-edge fade) is below this value. 0 (default) keeps every hit. Raise it to cut the weak, long-range and near-silhouette hits that carry most of the visible noise, at the cost of shorter reflections.";
> = 0.0;

uniform float EFX_SSR_GeometryEdgeMask < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Geometry Edge Masking"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Fades reflections out tightly around object silhouettes, where a screen-space trace is most likely to be wrong (a strength dial over the edge-mask threshold). The mask compares the receiver's trace normal with its two axial neighbours; a disagreement means the pixel sits on a depth/normal discontinuity. 0 (the default) costs no fetches; 1.0 gives the strongest silhouette fade. Applies to every implementation.";
> = 0.0;

uniform int EFX_SSR_ConeTracing <
    ui_category = "Reflections"; ui_label = "Roughness Cone Tracing"; ui_type = "combo";
    ui_items = "Off\0On\0";
    ui_tooltip = "Sample the shared scene mip pyramid for hit colors at a roughness-derived level-of-detail: a hit at distance d with roughness r reads the mip level of its cone footprint (the physically correct blur for rough reflections, which a mirror never triggers). Off always fetches the full-resolution scene. On requires fresh scene mips - only 'EchelonFX | Global Illumination' publishes the scene mip pyramid, so that effect must be enabled for this mode to engage (the pass silently skips to the full-resolution fetch without it, exactly as with any stale bus).";
> = 0;

uniform float EFX_SSR_MotionFade < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Reflection Motion Fade"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Controls how aggressively reflections fade during camera or object movement to minimize visual artifacts. 0 (the default) keeps reflections fully responsive at all times (may show artifacts during fast motion); higher values progressively reduce the reflection contribution when motion magnitude is high, so reflections fade smoothly instead of streaking or smearing. Applied in the temporal resolve as a motion-weighted attenuation on the history blend.";
> = 0.0;



// ===========================================================================
// Ray Tracing group. Unlike the other Lighting effects, Reflections always
// ray-marches (every SSR implementation IS a ray march), so there is no
// local Ray Tracing Implementation combo or "Override Ray Tracing" toggle
// here — the OverrideRT toggle was removed (non-functional in Reflections
// because the SSR march uses its own Reflections-category controls; the
// tight coupling of ray tracing and ray marching within the reflection
// systems makes the shared RT parameter override block inert here). The
// Adaptive Sampling group below is retained.


// ===========================================================================
// Adaptive Sampling group.
// ===========================================================================
uniform bool EFX_SSR_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip = "When enabled, this effect uses its own Sampling Policy selection below instead of the global setting published by the 'EchelonFX | Framework' effect's Adaptive Sampling group.\nDisabled by default: the effect follows the framework's global Enable Adaptive Sampling master switch.\nPreset-stored per-effect values are kept and reapply the moment this is enabled.";  ui_category_closed = 1;> = false;
uniform int EFX_SSR_SamplingPolicy <
    ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo";
    ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0";
    ui_tooltip = "Opt-in adaptive trace budget. The policy scales the march step budget of every implementation, while the bisection refinement follows the Quality ladder. The depth/edge modes fetch two extra depth samples for complexity; frame time is ReShade's last-frame duration, not a GPU-only timer.";
> = 0;
uniform float EFX_SSR_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip = "Frame budget (milliseconds) at which the frame-time guard starts reducing samples; requires a non-fixed sampling policy."; > = 16.7;
uniform float EFX_SSR_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Lower bound on the trace budget under frame-time pressure, as a ratio of the requested count (clamped to 0.25-1.0)."; > = 0.5;

// ===========================================================================
// Hidden source uniforms
// ===========================================================================
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_SSR_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture). The adaptive-sampling frame-time input
// is EFX_SSR_FrameTimeMs (the documented ReShade frametime source, milliseconds).
uniform float EFX_SSR_Timer < source = "timer"; hidden = true; >;
uniform float EFX_SSR_FrameTimeMs < source = "frametime"; hidden = true; >;
uniform int   EFX_SSR_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_SSR_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// ===========================================================================
// Blending group.
// ===========================================================================
uniform bool EFX_SSR_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity, restricted to the areas or regions where the reflections are active (the composite's reflection-weight region gates the blend exactly like the effect itself). Blending is implicitly active for this effect regardless of the framework's Blending settings. When disabled, the global full-screen Blending settings from the EchelonFX Framework effect apply.";  ui_category_closed = 1;> = false;
uniform int EFX_SSR_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo";
    ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0";
    ui_tooltip = "Composite method for the reflection layer: Normal composites the layer through the effect's own regional composition; Add through Darken are the classic per-channel blends; Color Dodge through Hard Mix extend the set with the Photoshop-style separable equations and the W3C non-separable Hue/Saturation/Color/Luminosity modes."; > = 0;
uniform float EFX_SSR_Opacity < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the reflection-composited result."; > = 1.0;

uniform bool EFX_SSR_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip = "When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass. When disabled, no local grain is applied here and the frame inherits the framework's global Film Grain settings.";
 ui_category_closed = 1;> = false;
uniform int EFX_SSR_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0";
    ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is enabled - the same grain family the framework's Film Grain Implementation routes to (Emulsion value-noise cells, Digital Sensor gaussians, Energy Conservative white noise, Rotated Perlin fields, Gaussian Multiplicative gain, Density Perlin, Quantized Halide, Simplex Gradient).";
> = 0;
uniform float EFX_SSR_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when Override Film Grain is enabled. Strength of the grain (0 bypasses before any noise evaluation)."; > = 0.0;
uniform float EFX_SSR_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when Override Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_SSR_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when Override Film Grain is enabled. The luminance the grain response is centered on."; > = 0.18;
uniform float EFX_SSR_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active when Override Film Grain is enabled. How far below the anchor the grain response fades out."; > = 0.18;
uniform float EFX_SSR_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active when Override Film Grain is enabled. How far above the anchor the grain response fades out."; > = 0.5;
uniform float EFX_SSR_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only active when Override Film Grain is enabled. Mix between monochrome grain and independent per-channel dye-layer grain."; > = 0.0;


// ===========================================================================
// Depth Buffer group.
// ===========================================================================
uniform bool  EFX_SSR_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, scoped by the effect presence factor. Depth is implicitly active for this effect. When disabled, the global full-screen settings from the EchelonFX Framework effect apply.";  ui_category_closed = 1;> = false;
uniform int   EFX_SSR_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the effect renders, in ReShade normalized linearized depth."; > = 0;
uniform float EFX_SSR_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset."; > = 0.0;
uniform float EFX_SSR_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset."; > = 1.0;
uniform float EFX_SSR_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points."; > = 0.02;

// ===========================================================================
// Motion Vectors group (consumer side of EchelonFX_Motion.fxh).
// ===========================================================================
uniform bool EFX_SSR_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip = "When enabled, this effect uses its own Motion Vectors settings (below) instead of the global settings published by the Framework. The override implicitly activates motion-vector consumption for this effect regardless of the global Enable Motion Vectors toggle - if the provider is not publishing (global toggle off), the effect falls back to its current-frame behavior without temporal reprojection.";  ui_category_closed = 1;> = false;
uniform bool EFX_SSR_UseMotionHistory <
    ui_category = "Motion Vectors"; ui_label = "Temporal Accumulation";
    ui_tooltip = "Reprojects the previous frame's reflection through the framework's published motion vectors and blends it in (History Weight below). Off by default, because the provider publishes ESTIMATED flow rather than engine vectors: for reflections a small reprojection error drags a previous-frame reflection across the new one, which reads as shimmer while standing still and as a shifting/warping reflection while the camera moves. With it off the effect shows the current-frame trace alone - the artefact-free configuration. Enable it when 'EchelonFX | Framework' is running a motion implementation and you want the noise floor lowered.";
> = false;

uniform float EFX_SSR_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Consumer-side acceptance threshold on the published vectors' confidence, applied while 'Override Motion Vectors' is enabled. Higher values reject uncertain reprojections harder - fewer ghosting artifacts at the cost of more pixels falling back to the current-frame trace."; > = 0.5;
uniform float EFX_SSR_HistoryWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Weight"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.05; ui_tooltip = "How much of the previous-frame reflection the temporal resolve carries forward (the exponential-moving-average history weight ceiling), applied to all six implementations when the Framework publishes motion vectors. While the estimated flow drives the resolve the effective weight is bounded at 0.5 (the estimated-flow bias smears by memory x bias, so the bound halves the trail); the control tunes within that bound and applies in full where the reprojection holds at rest. Higher values resolve the trace noise faster and further but trail genuine reflection changes for roughly 1/(1 - weight) frames; 0 keeps only the current frame."; > = 0.85;
uniform int EFX_SSR_HistoryClamp < ui_category = "Motion Vectors"; ui_label = "History Clamp"; ui_type = "combo"; ui_items = "Padded Range\0Variance Moments\0YCoCg Variance\0"; ui_tooltip = "Box shape of the store-time ghost clamp that confines the payload entering the history (the shared store clamp; the same nine neighborhood fetches in all modes). Padded Range (default) is the classic [min, max] box widened by 25% of its range per side. Variance Moments uses the neighborhood mean plus or minus 1.25 standard deviations, so a single hot estimate cannot legitimize its own history spike. YCoCg Variance computes the same moments box in YCoCg, so colored ghosts suppress harder. Applies to all six implementations."; > = 0;
uniform float EFX_SSR_AdaptiveFeedback < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Adaptive Feedback"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Divergence-driven reduction of the history blend: when the history diverges from the current-frame trace the feedback drops toward 80% of the History Weight, so genuinely changing reflections re-converge faster without lowering the noise resolution of static areas. 0 keeps the fixed EMA (default). Applies to all six implementations."; > = 0.0;
uniform float EFX_SSR_MotionDecay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Motion Decay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Motion-distance decay of the history blend: a reprojection that moves the history fetch far across the frame (256 px or more at full gain) receives no history at all, cutting the smear trails a noisy vector leaves on fast pans. 0 keeps the fixed EMA (default). Applies to all six implementations."; > = 0.0;
uniform float EFX_SSR_OklabTemporal < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Oklab Temporal Blend"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Perceptual temporal blending: interpolates the current-frame reflection trace with the reprojected history in Oklab perceptual color space instead of linear RGB, eliminating the hue-popping artifact during temporal convergence. 0 (the default) keeps the linear blend."; > = 0.0;
uniform float EFX_SSR_CatmullRomHistory < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Catmull-Rom History"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Sharpened history resample (Catmull-Rom, applied as a 0-extra-fetch Laplacian sharpen on the existing 4-tap bilinear resample): reduces the temporal blur cascade on high-feedback configurations. 0 (the default) keeps the bilinear resample."; > = 0.0;

// Chromatic Aberration group (Override toggle first; the local fringe rides the
// reflection regions while ON - the framework's global full-screen CA pass
// covers the frame while OFF).
uniform bool EFX_SSR_OverrideCA < ui_category = "Chromatic Aberration"; ui_category_toggle = 1; ui_label = "Override Chromatic Aberration"; ui_tooltip = "When enabled, this effect applies its own chromatic aberration (the settings below) restricted to the areas or regions where the reflections are active, layered on top of the framework's global full-screen CA pass. When disabled, no local fringe is applied here and the frame inherits the framework's global Chromatic Aberration settings.";  ui_category_closed = 1;> = false;
uniform int EFX_SSR_CA < ui_category = "Chromatic Aberration"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0RGB Shift\0Radial Zoom\0Spectral Dispersion\0Spectral Fringe\0Lens Profile\0"; ui_tooltip = "LOCAL lens-fringe style, only active when Override Chromatic Aberration is enabled - the same chromatic-aberration family the framework's Chromatic Aberration Implementation routes to (RGB Shift translates the red/blue channels radially, Radial Zoom scales them about the screen center, Spectral Dispersion sweeps a 7-wavelength prism-style dispersion, Spectral Fringe sweeps an 8-tap wavelength spread along the radial direction, Lens Profile applies the physical radial model). None costs nothing: the fringe signal short-circuits to exactly zero before any chromatic-aberration sampling happens. The fringe applies only where the reflections actually contribute (the composite's reflection-weight gate)."; > = 0;
uniform float EFX_SSR_CAStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's CA Strength - only active when Override Chromatic Aberration is enabled. Displacement magnitude of the selected chromatic-aberration style. 0 disables the fringing entirely."; > = 0.1;
uniform float EFX_SSR_CASpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Spread"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "LOCAL override for the framework's CA Spread (the spatial spread of the chromatic-aberration fringe). 1.0 (the default) keeps each style's calibrated displacement; higher values widen the fringe area; lower values tighten it. Applies only while 'Override Chromatic Aberration' is enabled; otherwise the framework global on control texel 9 is inherited."; > = 1.0;

// ===========================================================================
// Debanding & Dithering group.
// ===========================================================================
uniform bool EFX_SSR_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted to the areas or regions where the reflections are active (outside the composite region the stage passes through untouched). DD is implicitly active for this effect (the local modes apply even if the framework's modes are Off). When disabled, the global full-screen settings from the EchelonFX Framework effect apply.";  ui_category_closed = 1;> = false;
uniform int EFX_SSR_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector, applied to this effect's composite output only while 'Override Debanding & Dithering' is enabled. Off costs nothing; Standard runs one neighborhood pass at the resolved sampling quality; Advanced runs two passes, the second at a doubled radius."; > = 0;
uniform float EFX_SSR_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider: how far threshold-accepted neighborhood evidence may pull this effect's output toward the local average. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_SSR_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection threshold' slider, in LSB units of the resolved output bit depth: samples within this distance count as banding evidence, anything beyond is preserved as detail. Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_SSR_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector: Performance and Balanced sample 4 taps in one iteration, Quality and Ultra run two iterations (8 taps) with Ultra fading acceptance smoothly. Global follows the shared quality level. Applies only while 'Override Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_SSR_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector, applied to this effect's composite output after debanding: Off, Ordered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared high-pass-ranked dither tile). Both are temporally stable and bounded to half an LSB of the resolved output bit depth. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_SSR_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider: 1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved output bit depth). Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_SSR_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector: Auto resolves through ReShade's runtime macros. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;


// ===========================================================================
// Debug group (declared last so it sorts last).
// ===========================================================================
uniform int EFX_SSR_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo";
    ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Reflection / Confidence\0Banding Detection\0Debanding Contribution\0Dithering Signal\0";
    ui_tooltip = "Diagnostic views; 0-5 follow the shared EchelonFX debug contract. 6 shows the active trace's intermediates: red = reflection luminance (x4), green = hit confidence (0 on a miss, the per-implementation fade on a hit, the sky-fallback mask when the fallback fired), blue = a state code (0 = the march ran; 0.75 = outside the Depth Range; 0.5 = rejected by Surface Target Mode or Geometry Edge Masking; 1.0 = no usable depth buffer), so a black frame tells you which stage stopped it. Diagnostic frames poison the history tag. Views 7-9 show the shared Debanding & Dithering diagnostics.";
 ui_category_closed = 1;> = 0;

// ===========================================================================
// Shared constants.
// ===========================================================================
// The near plane of ReShade's OWN depth linearization. This must be 1.0, not the
// spatial reference's 0.5: ReShade.fxh's GetLinearizedDepth hardcodes
// `const float N = 1.0;` and returns  dn = d / (FAR - d*(FAR - 1)), which solves
// to  z_view = dn*(FAR - 1) + 1  - a linear depth normalized over [1 m, FAR].
// The projection scale below must therefore be lerp(1/FAR, 1, depth); using 0.5
// reconstructs every view position too close to the camera by 0.5*(1 - depth)
// metres, which compresses the whole reflection laterally toward the screen
// centre: -33% at 1.5 m, -25% at 2 m, -10% at 5 m, -5% at 10 m. It is a shared,
// systematic, sub-pixel-invisible error on all six implementations, and the
// reference cannot expose it because a plausible-looking mirror hides it.
static const float SSR_NEAR_PLANE       = 1.0;      // ReShade's hardcoded linearization N
// Receiver cutoff (the spatial reference's DEPTH_BOUNDARY default). Receivers at
// or beyond this normalized depth are treated as sky: no trace, closed region,
// poisoned history. Deliberately tighter than the shared marcher sky constant
// EFX_RT_SKY_Z = 0.999, exactly as the reference is.
static const float SSR_DEPTH_BOUNDARY   = 0.85;     // Stochastic SSR DEPTH_BOUNDARY (shared receiver cutoff)
static const float SSR_DEPTH_FADE_START = 0.75;     // Stochastic SSR DEPTH_FADE_START
static const float SSR_TAIL_FEATHERING  = 0.0;      // Stochastic SSR TAIL_FEATHERING
static const float SSR_EPSILON          = 1e-6;
// (The former SSR_DIELECTRIC_F0 register entry - the conservative-DDA
// reference's dielectric surface F0 - is removed: the unified-F0 rework
// routed every composite through the EFX_SSR_F0 slider and the constant
// ended with zero remaining references.)
// Mirror-ray validation. Every reference carries the identical test
// (`dot(mirrorDir, mirrorDir) < 0.001` in the stochastic, adaptive-thickness, glossy-blend and the
// exponential-stride/conservative-DDA lineage), so it is one shared constant rather than five copies.
static const float SSR_MIRROR_VALID_EPSILON = 0.001;
static const float SSR_PI                   = 3.14159265;  // the glossy-blend reference's cos(raybias * PI)
// The framework's Depth Buffer Baseline floors the near boundary of every depth
// range. Reflections are the one effect whose domain is the FAR part of the depth
// buffer (it already rejects receivers past SSR_DEPTH_BOUNDARY), so a near-UI
// baseline can only narrow that domain - and at the tooltip's own recommended
// value (80) it collapses the live band to [0.80, 0.85], i.e. 5% of the depth,
// which reads as "reflections do not render" in every implementation while the
// references (which have no baseline) are unaffected. The clamp below lets the
// baseline exclude at most a quarter of the reflection domain.
static const float SSR_BASELINE_MAX_FRACTION = 0.75;
// Debug view 6 state codes (blue channel).
static const float SSR_DEBUG_STATE_OUT_OF_RANGE = 0.75;
static const float SSR_DEBUG_STATE_GATED        = 0.50;
static const float SSR_DEBUG_STATE_NO_DEPTH     = 1.00;

// The Ray Length slider's neutral value: 0.02 reproduces every reference default.
static const float SSR_RAY_LENGTH_NEUTRAL     = 0.02;
// Surface Target softness (the documented approximation, see the gate below):
// half-width of the orientation ramp about the Surface Angle Threshold.
static const float SSR_SURFACE_GATE_SOFTNESS  = 0.05;

// ---------------------------------------------------------------------------
// REFERENCE CONSTANT REGISTER
// ---------------------------------------------------------------------------
// Every number the march cores use is declared here under the reference that
// owns it, carrying the reference's own symbol name and shipped default, so each
// march body reads like the reference line it came from and a line-by-line audit
// needs no second file open. Nothing is shared between implementations: two
// references that happen to use 0.01 for different purposes keep two constants,
// because they mean two different things and must be tunable independently.
//
// Only the genuinely cross-implementation quantities stay above this block: the
// receiver cutoff (SSR_DEPTH_BOUNDARY), the depth fade (SSR_DEPTH_FADE_START),
// the shared tail feathering, the dielectric F0 and the Ray Length neutral.
// ---------------------------------------------------------------------------
// ---- Stochastic SSR (the stochastic-lineage mirror march) -----------------
static const float SSR_STOCHASTIC_RAY_LENGTH_SCALE   = 9.0;    // RAY_LENGTH_SCALE
static const float SSR_STOCHASTIC_ORIGIN_BIAS        = -0.0004;// RAY_ORIGIN_BIAS
static const float SSR_STOCHASTIC_BIAS_DEPTH_SCALE   = 0.01;   // depth * RAY_ORIGIN_BIAS * 0.01
static const float SSR_STOCHASTIC_JITTER_SCALE       = 0.2;    // ROUGHNESS * 0.2
static const float SSR_STOCHASTIC_GATE_FRACTION      = 0.1;    // gateThreshold = reach * 0.1
static const float SSR_STOCHASTIC_EXTRA_THICKNESS    = 0.01;   // extraThickness
static const float SSR_STOCHASTIC_THICKNESS_SCALE    = 0.05;   // currentPos.z * 0.05
static const float SSR_STOCHASTIC_REFINE_SLOPE       = 0.01;   // finalDiff < z * 0.01 + 0.01
static const float SSR_STOCHASTIC_REFINE_FLOOR       = 0.01;
static const float SSR_STOCHASTIC_EDGE_FADE_WIDTH    = 0.05;   // smoothstep(0, 0.05, edgeFade)
// ---- Adaptive Thickness SSR (the adaptive-thickness lineage) ---------------
static const float SSR_ADAPTIVE_MAX_DIST               = 4.0;    // SSR_MAX_DIST
static const float SSR_ADAPTIVE_DIST_FADE              = 10.0;   // SSR_DIST_FADE
static const float SSR_ADAPTIVE_FADE_DISTANCE          = 4.999;  // FadeDistance default
static const float SSR_ADAPTIVE_THICKNESS_THRESHOLD    = 0.003;  // THICKNESS_THRESHOLD
static const float SSR_ADAPTIVE_NDOTV_FLOOR            = 0.2;    // max(NdotV, 0.2)
static const float SSR_ADAPTIVE_STEP_THICKNESS_SCALE   = 1.5;    // rayStepSizeZ * 1.5
static const float SSR_ADAPTIVE_RAY_DEPTH_SCALE        = 0.2;    // * (1 + rayDepth * 0.2)
static const int   SSR_ADAPTIVE_MAX_MISSES             = 4;      // MAX_MISSES
static const float SSR_ADAPTIVE_HEAD_ON_LIMIT          = 0.9;    // dot(viewDir, normal) > 0.9
static const float SSR_ADAPTIVE_ORIGIN_BIAS_BASE       = 0.0005; // (0.0005 + depth * 0.02)
static const float SSR_ADAPTIVE_ORIGIN_BIAS_DEPTH      = 0.02;
static const float SSR_ADAPTIVE_JITTER_SCALE           = 0.15;   // EnableRayJitter scale
static const float SSR_ADAPTIVE_EDGE_MASK_FLOOR        = 0.001;  // smoothstep(0, 0.001, edgeDist)
static const float SSR_ADAPTIVE_SKY_FALLBACK_DEPTH     = 1.2;    // depth * 1.2 + 0.012
static const float SSR_ADAPTIVE_SKY_FALLBACK_BASE      = 0.012;
static const float SSR_ADAPTIVE_SKY_FALLBACK_MAX       = 10.0;
static const float SSR_ADAPTIVE_SKY_FALLBACK_TOP       = 0.2;    // smoothstep(0, 0.2, 1 - uv.y)
static const float SSR_ADAPTIVE_SKY_FALLBACK_UPWARD    = 5.0;    // rayDir.y * 5
static const float SSR_ADAPTIVE_DEGENERATE_EPSILON     = 1.0e-4; // dot(deltaUV, deltaUV) guard (verbatim: ||deltaUV|| < 0.01)
static const float SSR_ADAPTIVE_GEO_MASK_LOW           = 0.05;   // smoothstep(0.05, EDGE_MASK_THRESHOLD, ..)
static const float SSR_ADAPTIVE_GEO_MASK_THRESHOLD     = 1.0;    // EDGE_MASK_THRESHOLD
// ---- Linear Trace SSR (the linear-trace lineage) --------------------------
static const float SSR_LINEAR_STEP_SCALE           = 2.0;    // viewPos.z * 2.0
static const float SSR_LINEAR_DEPTH_THICKNESS      = 0.01;   // DepthThickness
static const float SSR_LINEAR_DEPTH_MIN            = 0.001;  // sampleDepth > 0.001
static const float SSR_LINEAR_DEPTH_MAX            = 0.999;  // sampleDepth < 0.999
static const float SSR_LINEAR_STEP_COUNT           = 32.0;   // the reference's 32-step march
static const float SSR_LINEAR_JITTER_SCALE         = 0.1;    // shared-Roughness approximation
static const float SSR_LINEAR_BAND_STRIDE_SCALE    = 1.5;    // documented D5 band floor
// ---- Exponential Trace SSR (the exponential-stride lineage) ---------------
static const float SSR_EXPONENTIAL_RAY_INC               = 1.6;    // SSR_RAY_INC
static const float SSR_EXPONENTIAL_ACCEPT_RANGE          = 2.5;    // SSR_ACCEPT_RANGE
static const float SSR_EXPONENTIAL_JITTER_BASE           = 0.25;   // SSR_JITTER_AMOUNT
static const float SSR_EXPONENTIAL_JITTER_ROUGHNESS      = 0.75;   // 0.25 + roughness * 0.75
static const float SSR_EXPONENTIAL_STEP_BASE             = 0.2;    // ray.step base
static const float SSR_EXPONENTIAL_STEP_JITTER           = 0.05;   // + 0.05 * jitter * amount
static const float SSR_EXPONENTIAL_GRAZING_FLOOR         = 1e-3;   // rcp(1e-3 + saturate(...))
static const float SSR_EXPONENTIAL_STEP_FLOOR            = 1e-7;
static const float SSR_EXPONENTIAL_FADE_DIST             = 0.8;    // SSR_FADE_DIST: saturate(1 - depth / 0.8)
static const float SSR_EXPONENTIAL_JITTER_NEUTRAL        = 0.1;    // the shared Roughness default the jitter amount compensates
// ---- Glossy Blend SSR (the glossy-blend lineage) --------------------------
static const float SSR_GLOSSY_STEP_SCALE               = 0.01;   // position.z * 0.01
static const float SSR_GLOSSY_STEP_NOISE               = 1.0;    // STEPNOISE
// SSR_GLOSSY_RAY_INC (the lineage's RAYINC=2.0) is now quality-scaled inline
// in EFX_SSR_TraceGlossyBlend via the lineage's own RayIncPreset
// {2.0, 1.14, 1.045, 1.02} - see the trace function for the derivation.
static const float SSR_GLOSSY_RAY_DEPTH                = 5.0;    // RAYDEPTH
static const float SSR_GLOSSY_INV_TONEMAPPER_FLOOR     = 1.001;  // InvTonemapper denominator
static const float SSR_GLOSSY_EXPONENT_FLOOR           = 1e-6;
static const float SSR_GLOSSY_INV_TONEMAPPER_DENOM_FLOOR = 1.0e-3;
static const float SSR_GLOSSY_DEPTH_FADE               = 0.8;    // depthfade: FadeFac = 1 - pow(depth, ITM(0.8))
static const float SSR_GLOSSY_FRESNEL_EXPONENT         = 4.0;    // EXP (lerped to 0 by roughness, exactly as the reference)
// ---- Hi-Z Conservative SSR (the conservative-DDA lineage) -----------------
static const float SSR_CONSERVATIVE_LIFT_STEP                = 0.1;    // normalize(increment) * 0.1 (world units)
static const float SSR_CONSERVATIVE_STEP_GROWTH              = 1.05;   // step > maxSteps: *= 1.05
static const float SSR_CONSERVATIVE_THICKNESS_BASE           = 0.01;   // (0.01 + thickness)
static const float SSR_CONSERVATIVE_THICKNESS_SCALE          = 320.0;  // * 320
static const float SSR_CONSERVATIVE_THICKNESS_DEPTH_BIAS     = 0.25;   // * (0.25 + depth)
static const float SSR_CONSERVATIVE_THICKNESS_DEPTH_WEIGHT   = 2.0;    // * saturate(depth * 2)
static const float SSR_CONSERVATIVE_SNAP_GROWTH              = 2.5;    // * (1 + depth * 2.5)
static const float SSR_CONSERVATIVE_SNAP_FLOOR               = 0.01;   // max(0.01, ...)
static const float SSR_CONSERVATIVE_BEHIND_DISTANCE_SCALE    = 2.0;    // + distance(...) * 2.0
static const float SSR_CONSERVATIVE_BEHIND_WINDOW_SCALE      = 2.0;    // + 2 * abs(behind.z - scene.z)
static const float SSR_CONSERVATIVE_BEHIND_Z_WINDOW          = 50.0;   // z >= screen.z + 50 && window >= 50
static const float SSR_CONSERVATIVE_NORMAL_DISAGREEMENT      = 0.2;    // distance(hitN, targetN) >= 0.2
static const float SSR_CONSERVATIVE_NORMAL_RETRY_DELTA       = 16.0;   // neighbor z delta that invalidates a normal
static const float SSR_CONSERVATIVE_AVOID_THIN               = 0.75;   // fGIAvoidThin (window < depth * 100 * 0.75 rejects)
static const float SSR_CONSERVATIVE_ROUGHNESS_PROMOTION      = 0.1;    // drtf.y >= 0.1 promotes behind-hits
static const float SSR_CONSERVATIVE_ROUGHNESS_INFLATE        = 0.005;  // depth += depth * roughness * 0.1 * 0.05
static const int   SSR_CONSERVATIVE_THICKNESS_RADIUS         = 4;      // the thickness walk radius
static const float SSR_CONSERVATIVE_THICKNESS_CONTINUITY     = 0.015;  // depthLimit = refDepth * 0.015
static const float SSR_CONSERVATIVE_ROUGHNESS_CONTRAST       = 4.0;    // luma-contrast roughness scale
static const float SSR_CONSERVATIVE_MERGING_ROUGHNESS        = 0.5;    // fSSRMergingRoughness
static const float SSR_CONSERVATIVE_MERGING_ORIENTATION      = 0.5;    // fSSRMergingOrientation
static const float SSR_CONSERVATIVE_DISTANCE_FADE            = 0.9;    // fDistanceFading (linear back to source past 0.9)
static const float SSR_CONSERVATIVE_SKY_DEPTH                = 0.999;  // fSkyDepth
static const float3 SSR_CONSERVATIVE_PREFERRED_ORIENTATION   = float3(0.0, 0.89442719, -0.4472136); // normalize(0, up, toward-camera)
static const float SSR_CONSERVATIVE_JITTER_SCALE             = 0.12;   // shared-Roughness approximation
static const int   SSR_CONSERVATIVE_STEP_BUDGET_MULTIPLIER   = 2;      // step < maxSteps * 2
static const int   SSR_CONSERVATIVE_LOOP_GUARD               = 1024;   // 2 * the 512-stride top budget
// The suite's shared Roughness default, the baseline the mirror-only lineages
// (Adaptive Thickness, Linear Trace, Exponential, Conservative DDA) compensate
// so their shipped state reproduces each reference's pure mirror.
static const float SSR_ROUGHNESS_SHARED_DEFAULT             = 0.1;

// ===========================================================================
// Unit conversions. These three functions are the ONLY place the far-plane
// scale appears; the source-contract validator pins their presence so a
// normalized/metric mix cannot creep back into a march body.
// ===========================================================================
float EFX_SSR_NormalizedToMetricDepth(float normalizedDepth)
{
    return normalizedDepth * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE;
}

float EFX_SSR_MetricToNormalizedDepth(float metricDepth)
{
    return metricDepth * rcp(RESHADE_DEPTH_LINEARIZATION_FAR_PLANE);
}

float EFX_SSR_OneMeterNormalized()
{
    return EFX_SSR_MetricToNormalizedDepth(1.0);
}

// The Ray Length slider as a per-implementation reach scale (D1).
float EFX_SSR_RayLengthScale()
{
    return EFX_SSR_RayLength / SSR_RAY_LENGTH_NEUTRAL;
}

// ===========================================================================
// Projection helpers (the stochastic reference's UVToViewSpace / ViewSpaceToUV, verbatim).
// ===========================================================================
// The ONE depth-space conversion of this file: ReShade's normalized linear depth
// -> the march's space coordinate. Because ReShade normalizes over [1 m, FAR],
// z_view = depth*(FAR-1) + 1, so the space coordinate is z_view/FAR =
// depth*(1 - 1/FAR) + 1/FAR.
float EFX_SSR_DepthToSpace(float depth, float nearRatio, float diffRatio)
{
    return mad(depth, diffRatio, nearRatio);
}

// ISOTROPIC view space: the same scale on x, y AND z, so the space is exactly
// metric/FAR and a unit direction is a true direction.
//
// The shipped form returned `depth` as z while scaling x/y by the projection
// scale. Those are not the same number: x/y carry z_view/FAR (proportional to
// metres) and z carried the normalized depth, so the space was anisotropic by
// z_view/(FAR*depth) = 1 + 1/z_view -- 3.0x at 1.5 m, 2.0x at 2 m, 1.25x at 5 m,
// 1.11x at 10 m. Every unit ray direction therefore had its z component divided
// by that factor, so reflections marched 67% too shallow at 1.5 m, 50% at 2 m and
// 20% at 5 m and landed progressively too far across the screen. It is shared by
// all six implementations and cannot be corrected by any per-core work.
float3 EFX_SSR_UVToViewSpace(float2 uv, float depth, float tanHalfFOVY, float tanHalfFOVX,
                             float nearRatio, float diffRatio)
{
    float projection_scale = EFX_SSR_DepthToSpace(depth, nearRatio, diffRatio);
    float ndc_x = mad(uv.x, 2.0, -1.0);
    float ndc_y = mad(uv.y, -2.0, 1.0);
    return float3(ndc_x * tanHalfFOVX * projection_scale,
                  ndc_y * tanHalfFOVY * projection_scale,
                  projection_scale);
}

float2 EFX_SSR_ViewSpaceToUV(float3 view_pos, float tanHalfFOVY, float tanHalfFOVX,
                             float nearRatio, float diffRatio)
{
    // view_pos.z IS the projection scale now (the isotropic space), so the
    // inverse needs no near/far lerp - dividing by z is exact.
    float inv_projection_scale = rcp(max(view_pos.z, 1.0e-9));
    float ndc_x = view_pos.x * rcp(tanHalfFOVX) * inv_projection_scale;
    float ndc_y = view_pos.y * rcp(tanHalfFOVY) * inv_projection_scale;
    return float2(mad(ndc_x, 0.5, 0.5), mad(ndc_y, -0.5, 0.5));
}

// ---------------------------------------------------------------------------
// The conservative-DDA reference's own world (its getWorldPosition /
// getScreenPosition), reproduced COMPLETE (the D10 rewrite). The reference's
// world is  wp = ((uv - 0.5) * depth, depth) * (W, H, FAR)  with y pointing
// DOWN the screen and z in FAR-PLANE UNITS - every one of its constants (the
// 0.1 lift, the 1-unit DDA cells, the x320 thickness window, the +50
// behind-clause, the screen-diagonal march cap, the 16-unit normal retry) is
// written in those units. The previous port kept z normalized, which divided
// every z magnitude by FAR (~1000x) and degenerated the hit windows: the x320
// window grew past the entire depth range at depth > ~0.2, so window 3 always
// passed and the mixed-unit distances admitted anything.
//
// The reference's world is exact METRIC view space (y-down) when the game's
// focal length in pixels equals FAR - its FOV Correction control exists to
// fix the shear when it does not. The port derives the correction
// analytically from the effect's own Camera Field Of View instead
// (corr = FAR / focal), so the space is always isotropic and the manual
// correction is never needed:
//   wp.x = (uv.x - 0.5) * d * W * corr = (uv.x - 0.5) * 2 * tanH * z_view
// with z_view = d * FAR, i.e. the same metric x the canonical space produces,
// with y negated. Directions crossing between the two spaces must therefore
// take the full Jacobian (x * W/(2*tanH), y * -H/(2*tanV), z * FAR) - never a
// bare axis flip, which is ~1000x off on the lateral components and was the
// second root cause of the reflections appearing in unnatural positions.
// ---------------------------------------------------------------------------
float EFX_SSR_PixelViewCorrection(float tanV)
{
    // Focal length in pixels from the vertical FOV; corr = FAR / focal makes
    // the pixel-view isotropic (the reference's fovCorrectedBufferSize).
    float focalPixels = 0.5 * (float)BUFFER_HEIGHT / max(tanV, 1.0e-4);
    return RESHADE_DEPTH_LINEARIZATION_FAR_PLANE / max(focalPixels, 1.0);
}

float3 EFX_SSR_UVToPixelView(float2 uv, float depth, float correction)
{
    return float3((uv.x - 0.5) * depth * (float)BUFFER_WIDTH * correction,
                  (uv.y - 0.5) * depth * (float)BUFFER_HEIGHT * correction,
                  depth * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE);
}

// The reference's getScreenPosition: (uv.xy, normalized z). The z bounds make
// the in-screen test reject points behind the camera or beyond the far plane.
float3 EFX_SSR_PixelViewToScreen(float3 pos, float correction)
{
    float3 r = pos * float3((float)BUFFER_RCP_WIDTH / correction,
                            (float)BUFFER_RCP_HEIGHT / correction,
                            rcp(RESHADE_DEPTH_LINEARIZATION_FAR_PLANE));
    r.xy *= rcp(max(r.z, 1.0e-9));
    return float3(r.x + 0.5, r.y + 0.5, r.z);
}

// ---------------------------------------------------------------------------
// The reference's normal reconstruction, in ITS world (computeNormal +
// getNormal): cross(center - north, center - east) over one-pixel neighbors,
// negated to point OUT of the surface (toward the camera), with the >16-unit
// neighbor-delta validity retry (reversed neighbors) exactly as its normal
// prepass does. Both normals of the disagreement gate come from this one
// function, so the comparison is space-consistent.
// ---------------------------------------------------------------------------
// Caller-held-depth form: identical reconstruction, but the center texel's
// linearized depth is supplied by the caller instead of being re-fetched.
// Two call sites already hold the exact value (the trace setup's centerDepth
// and the conservative bounce's pre-inflation DRTF fetch), so the re-fetch
// was a duplicate point sample of the same coordinate on the same path.
float3 EFX_SSR_PixelViewNormalD(float2 uv, float correction, float centerDepthHeld)
{
    float2 px = ReShade::PixelSize;
    float dC = centerDepthHeld;
    float3 pC = EFX_SSR_UVToPixelView(uv, dC, correction);
    float2 uvN = uv - float2(0.0, px.y); // north = one pixel up-screen
    float2 uvE = uv + float2(px.x, 0.0); // east  = one pixel right
    float3 pN = EFX_SSR_UVToPixelView(uvN, EFX_SampleDepth(uvN), correction);
    float3 pE = EFX_SSR_UVToPixelView(uvE, EFX_SampleDepth(uvE), correction);
    float3 n = cross(pC - pN, pC - pE);
    float mD = max(abs(pC.z - pN.z), abs(pC.z - pE.z));
    if (mD > SSR_CONSERVATIVE_NORMAL_RETRY_DELTA)
    {
        // Retry with the neighbors reversed (the reference's reverse pass).
        float2 uvS = uv + float2(0.0, px.y);
        float2 uvW = uv - float2(px.x, 0.0);
        float3 pS = EFX_SSR_UVToPixelView(uvS, EFX_SampleDepth(uvS), correction);
        float3 pW = EFX_SSR_UVToPixelView(uvW, EFX_SampleDepth(uvW), correction);
        n = cross(pC - pS, pC - pW);
    }
    float n2 = dot(n, n);
    return (n2 > 0.0) ? -n * rsqrt(n2) : float3(0.0, 0.0, -1.0);
}

// Fetching wrapper for call sites that do not hold the center texel's depth
// (the disagreement gate's hit normal): identical reconstruction, one extra
// point fetch.
float3 EFX_SSR_PixelViewNormal(float2 uv, float correction)
{
    return EFX_SSR_PixelViewNormalD(uv, correction, EFX_SampleDepth(uv));
}

// ===========================================================================
// Normal reconstruction (the stochastic reference's PS_ReconstructNormals, verbatim: the
// short-side cross form). Returns the outward normal, which in this projection
// points TOWARD the camera.
// ===========================================================================
float3 EFX_SSR_ReconstructNormal(float2 uv, float centerDepth, float tanHalfFOVY, float tanHalfFOVX,
                                 float nearRatio, float diffRatio)
{
    // The reconstruction baseline is a control: at 1 px the neighbour taps sit on
    // the depth buffer's own noise on grazing surfaces, which flips the derived
    // tangent frame between frames and shows up as reflections that shift as the
    // camera moves. The references invest real hardware in this (the stochastic reference's 9x9
    // smooth-normal prepass, the glossy-blend reference's separate SNH/SNV passes, the adaptive-thickness reference's normal
    // smoothing); widening the baseline is the zero-fetch approximation of the same
    // stabilisation.
    float2 offsetX = float2(ReShade::PixelSize.x * max(EFX_SSR_NormalRadius, 1.0), 0.0);
    float2 offsetY = float2(0.0, ReShade::PixelSize.y * max(EFX_SSR_NormalRadius, 1.0));
    // The caller already holds the center fetch at every call site.
    float3 pC = EFX_SSR_UVToViewSpace(uv, centerDepth, tanHalfFOVY, tanHalfFOVX, nearRatio, diffRatio);
    float3 pL = EFX_SSR_UVToViewSpace(uv - offsetX, EFX_SampleDepth(uv - offsetX), tanHalfFOVY, tanHalfFOVX, nearRatio, diffRatio);
    float3 pR = EFX_SSR_UVToViewSpace(uv + offsetX, EFX_SampleDepth(uv + offsetX), tanHalfFOVY, tanHalfFOVX, nearRatio, diffRatio);
    float3 pT = EFX_SSR_UVToViewSpace(uv - offsetY, EFX_SampleDepth(uv - offsetY), tanHalfFOVY, tanHalfFOVX, nearRatio, diffRatio);
    float3 pB = EFX_SSR_UVToViewSpace(uv + offsetY, EFX_SampleDepth(uv + offsetY), tanHalfFOVY, tanHalfFOVX, nearRatio, diffRatio);
    float3 diffX2 = pR - pC;
    float3 diffX1 = pC - pL;
    float3 diffY2 = pB - pC;
    float3 diffY1 = pC - pT;
    // SOFT pick instead of the reference's binary one. A binary pick between two
    // candidates that both sit on the depth buffer's noise floor flips frame to
    // frame as the camera moves, which is what makes reflections appear to shift;
    // widening the baseline makes each candidate noisier and the flip more likely.
    // Weighting the two by their inverse squared length removes the discontinuity at
    // no fetch cost, and an opposite-direction pair (a real silhouette) keeps the
    // shorter candidate so the cross product never collapses.
    float lenX2 = dot(diffX2, diffX2);
    float lenX1 = dot(diffX1, diffX1);
    float3 ddx;
    if (dot(diffX2, diffX1) <= 0.0) ddx = (lenX2 < lenX1) ? diffX2 : diffX1;
    else
    {
        float wx2 = rcp(1.0 + lenX2);
        float wx1 = rcp(1.0 + lenX1);
        ddx = (diffX2 * wx2 + diffX1 * wx1) * rcp(max(wx2 + wx1, 1e-20));
    }
    float lenY2 = dot(diffY2, diffY2);
    float lenY1 = dot(diffY1, diffY1);
    float3 ddy;
    if (dot(diffY2, diffY1) <= 0.0) ddy = (lenY2 < lenY1) ? diffY2 : diffY1;
    else
    {
        float wy2 = rcp(1.0 + lenY2);
        float wy1 = rcp(1.0 + lenY1);
        ddy = (diffY2 * wy2 + diffY1 * wy1) * rcp(max(wy2 + wy1, 1e-20));
    }
    // DO NOT use EFX_SafeNormalize here. Its EFX_EPSILON floor
    // (v * rsqrt(max(dot(v,v), 1e-6))) is calibrated for unit-scale vectors, and
    // this cross product is not one: the reconstruction differences are one pixel
    // of a NORMALIZED-depth projection, so |cross| runs 7e-12 at 2 m to 1.7e-6 at
    // the far plane and dot(cross,cross) is 4e-23..3e-12 - below the 1e-6 floor
    // across the ENTIRE depth range. The floor therefore always wins, rsqrt
    // returns 1000, and the returned "normal" has length 1e-9..1e-3 instead of 1.
    // A null normal makes reflect(-viewDir, normal) return the view direction
    // unchanged, so every implementation marched straight down the camera ray and
    // sampled unrelated screen content: reflections that render, but are wrong on
    // every core at once. Normalize against the vector's own length (exact-zero
    // guard only), exactly as the references' HLSL normalize() does.
    float3 n = cross(ddx, ddy);
    float n2 = dot(n, n);
    return (n2 > 0.0) ? n * rsqrt(n2) : float3(0.0, 0.0, -1.0);
}

// ===========================================================================
// Bump detail (the stochastic reference's CalculateBumpyNormal, verbatim). Perturbs the
// geometric normal with backbuffer luma gradients.
// ===========================================================================
// Pristine-frame luma source for the Detail gradient. When the
// EFX_SSR_UsePristineFrame combo selects Pristine Frame AND the framework is running, the
// gradient is computed from the framework-captured pristine pre-effect frame
// (EchelonFX_FrameworkOriginal) instead of the live frame. This makes the
// Detail control's behavior deterministic regardless of which EchelonFX
// effects are ordered upstream. Bit-identical at default (Current Frame): the
// live back buffer is sampled, the default behavior unchanged.
float3 EFX_SSR_DetailSource(float2 uv, bool frameworkActive)
{
    return (EFX_SSR_UsePristineFrame == 1 && frameworkActive)
        ? tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb
        : EFX_SampleColor(uv).rgb;
}

float3 EFX_SSR_CalculateBumpyNormal(float2 uv, float3 geoNormal, float bumpScale, bool frameworkActive)
{
    if (bumpScale <= 0.0) return geoNormal;
    // Two independent knobs: bumpScale is the perturbation strength (the reference's
    // BUMP_SCALE), the radius is the tap spacing. Widening the spacing low-passes the
    // luma gradient, which is what makes Detail usable without shimmer.
    float2 texelSize = ReShade::PixelSize * max(EFX_SSR_DetailRadius, 1.0) * bumpScale;
    // BT.601 weights: the reference lineage computes its detail luma over the
    // Rec.601 coefficients (a deliberately different spec from the shared
    // BT.709 EFX_Luma - same rationale as EFX_Blend_Lum in EchelonFX_Common.fxh).
    float3 lumaWeights = float3(0.299, 0.587, 0.114);
    float lumaCenter = dot(EFX_SSR_DetailSource(uv, frameworkActive), lumaWeights);
    float lumaRight  = dot(EFX_SSR_DetailSource(uv + float2(texelSize.x, 0.0), frameworkActive), lumaWeights);
    float lumaBottom = dot(EFX_SSR_DetailSource(uv + float2(0.0, texelSize.y), frameworkActive), lumaWeights);
    float dx = (lumaRight - lumaCenter) * 2.5;
    float dy = (lumaBottom - lumaCenter) * 2.5;
    float3 up = (abs(geoNormal.z) < 0.999) ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    float3 tangent = EFX_SafeNormalize(cross(up, geoNormal));
    float3 bitangent = cross(geoNormal, tangent);
    float3 bumpVec = normalize(float3(-dx, -dy, 1.0));
    // The sum below is unit-scale (an orthonormal construction), so the shared
    // epsilon floor is correct here - unlike the cross-product reconstruction
    // above, which needs its own exact-normalize.
    return EFX_SafeNormalize(tangent * bumpVec.x + bitangent * bumpVec.y + geoNormal * bumpVec.z);
}

// ===========================================================================
// Depth fade (the stochastic reference's CalculateDepthFade, verbatim).
// ===========================================================================
float EFX_SSR_CalculateDepthFade(float depth)
{
    float fadeStartDepth = SSR_DEPTH_BOUNDARY * SSR_DEPTH_FADE_START;
    float fadeRange = SSR_DEPTH_BOUNDARY - fadeStartDepth;
    return 1.0 - saturate((depth - fadeStartDepth) / fadeRange);
}

// ---------------------------------------------------------------------------
// PER-IMPLEMENTATION RECEIVER BOUNDARY. Each reference rejects receivers at
// its own sky depth; the shared 0.85 is ONLY the stochastic lineage's
// DEPTH_BOUNDARY. Applying it to the other five truncated their domains
// (the adaptive-thickness, linear-trace and conservative-DDA references all
// trace to ~0.999; the glossy-blend reference gates at its SkyDepth 0.99; the
// exponential-stride reference's fade is already zero at 0.8, so receivers
// past that are skipped as fully-faded work).
// ---------------------------------------------------------------------------
float EFX_SSR_ReceiverBoundary(int impl)
{
    if (impl == 0) return SSR_DEPTH_BOUNDARY;              // the stochastic reference's DEPTH_BOUNDARY
    if (impl == 3) return SSR_EXPONENTIAL_FADE_DIST;      // the exponential-stride reference's fade reaches zero here
    if (impl == 4) return 0.99;                           // the glossy-blend reference's SkyDepth
    return 0.999;                                         // the adaptive-thickness / linear-trace / conservative-DDA references
}

// ---------------------------------------------------------------------------
// PER-IMPLEMENTATION COMPOSITE DEPTH FADE. Each reference fades the
// reflection with receiver depth through its own law; the shared ramp is only
// the stochastic lineage's. Applied to the layer (equivalent to the weight
// under the conservation composite, whose blend weight carries the layer's
// own magnitude).
// ---------------------------------------------------------------------------
float EFX_SSR_CompositeDepthFade(int impl, float depth)
{
    if (impl == 0) return EFX_SSR_CalculateDepthFade(depth);                    // the stochastic reference's late ramp
    if (impl == 1) return 1.0;                                                     // adaptive: its trace-side FadeDistance term is its only fade
    if (impl == 2) return 1.0;                                                     // linear: no reference fade
    if (impl == 3) return saturate(1.0 - depth / SSR_EXPONENTIAL_FADE_DIST);      // the exponential-stride reference's saturate(1 - d/0.8), a ramp from depth 0
    if (impl == 4)
    {
        // The glossy-blend reference: FadeFac = 1 - pow(depth, InvTonemapper(0.8)).
        float itm = SSR_GLOSSY_DEPTH_FADE / max(SSR_GLOSSY_INV_TONEMAPPER_FLOOR - SSR_GLOSSY_DEPTH_FADE, 1.0e-3);
        return 1.0 - pow(saturate(depth), itm);
    }
    // The conservative-DDA reference's distance fading: full until 0.9, then a
    // linear blend back to the raw source (never a hard zero at the far plane).
    return 1.0 - saturate((depth - SSR_CONSERVATIVE_DISTANCE_FADE) / (1.0 - SSR_CONSERVATIVE_DISTANCE_FADE));
}

bool EFX_SSR_IsOOB(float2 uv)
{
    return any(uv < 0.0) || any(uv > 1.0);
}

// ===========================================================================
// Surface Target gate (the adaptive-thickness lineage's orientationIntensity,
// remapped onto the EchelonFX selector order: 0 All, 1 Floors, 2 Walls,
// 3 Ceilings, 4 Floors + Ceilings. The lineage's own ReflectionMode order is
// not followed verbatim because EchelonFX places All at index 0 (the more
// conventional default-position); D8).
// ===========================================================================
float EFX_SSR_SurfaceTargetGate(float3 normal)
{
    int mode = EFX_SSR_SurfaceTarget;
    if (mode <= 0 || mode > 4) return 1.0; // All (index 0) and any out-of-contract value
    float thr = EFX_SSR_SurfaceAngle;
    bool showFloor = (mode == 1 || mode == 4);
    bool showWall  = (mode == 2);
    bool showCeil  = (mode == 3 || mode == 4);
    // DOCUMENTED APPROXIMATION. The reference's orientationIntensity is a hard
    // 0/1 step about OrientationThreshold, which paints a visible seam wherever a
    // receiver curves through the threshold (the floor-to-wall fillet of a
    // corridor, the rim of a bowl). The gate here ramps across a narrow band
    // about the threshold instead: identical at the poles, continuous through the
    // transition, and consumed as an ordinary mask multiplier by every core (the
    // reference's own finalMask form is reflectionAlpha * fresnelFade *
    // orientationIntensity, so the multiply IS the reference structure - only the
    // step becomes a ramp). The band is half a thousandth of the angle's own
    // domain per step so the visible footprint stays sub-pixel on flat receivers.
    float soft = SSR_SURFACE_GATE_SOFTNESS;
    float floorFactor = showFloor ? smoothstep(thr - soft, thr + soft, normal.y) : 0.0;
    float ceilFactor  = showCeil  ? smoothstep(thr - soft, thr + soft, -normal.y) : 0.0;
    if (showWall)
    {
        // Walls own the remainder of the orientation domain, so the three
        // classes always partition it exactly (no gap, no double count).
        return saturate(1.0 - max(floorFactor, ceilFactor));
    }
    return saturate(max(floorFactor, ceilFactor));
}

// ===========================================================================
// Geometry edge mask (the adaptive-thickness reference's PS_TraceRays geoMask). The reference compares the
// receiver's normal with the +x and +y neighbours and fades the reflection where
// either disagrees, which hides the tracing errors that cluster on silhouettes.
// Resolved once per pixel and carried to every core through the trace setup, so
// the feature is shared by all six implementations instead of living in one.
// Zero-cost when disabled: the caller's uniform branch skips the two normal
// reconstructions entirely.
// ===========================================================================
float EFX_SSR_ResolveGeometryEdgeMask(float2 uv, float3 normal, float tanV, float tanH,
                               float nearRatio, float diffRatio)
{
    float strength = EFX_SSR_GeometryEdgeMask;
    if (strength <= 0.0) return 1.0;
    float2 px = ReShade::PixelSize;
    float2 uvR = uv + float2(px.x, 0.0);
    float2 uvD = uv + float2(0.0, px.y);
    float3 nR = EFX_SSR_ReconstructNormal(uvR, EFX_SampleDepth(uvR), tanV, tanH, nearRatio, diffRatio);
    float3 nD = EFX_SSR_ReconstructNormal(uvD, EFX_SampleDepth(uvD), tanV, tanH, nearRatio, diffRatio);
    // REFERENCE: geoMask = 1 - smoothstep(0.05, EDGE_MASK_THRESHOLD,
    //                                     length(normal - nR) + length(normal - nD)).
    float disagreement = length(normal - nR) + length(normal - nD);
    float geoMask = 1.0 - smoothstep(SSR_ADAPTIVE_GEO_MASK_LOW, SSR_ADAPTIVE_GEO_MASK_THRESHOLD, disagreement);
    // The reference's EDGE_MASK_THRESHOLD is a constant; the shared slider is a
    // strength dial over the resulting mask so it stays neutral at 0.
    return saturate(lerp(1.0, geoMask, strength));
}

// ===========================================================================
// Bayer ordered dither (the exponential-stride reference's bayer(), unrolled for max_level = 3). Used by the
// Exponential core exactly as its reference uses it. The reference's integer
// `% 2` is expressed arithmetically (the suite's SM3 portability rule bans
// integer modulo).
// ===========================================================================
float EFX_SSR_Bayer4x4(float2 pixel)
{
    float finalBayer = 0.0;
    float finalDivisor = 0.0;
    {
        float layerMult = 4.0;
        float2 bc = floor(pixel * 0.25);
        bc = bc - floor(bc * 0.5) * 2.0;
        float line0202 = bc.x * 2.0;
        finalBayer += lerp(line0202, 3.0 - line0202, bc.y) / 3.0 * layerMult;
        finalDivisor += layerMult;
    }
    {
        float layerMult = 16.0;
        float2 bc = floor(pixel * 0.5);
        bc = bc - floor(bc * 0.5) * 2.0;
        float line0202 = bc.x * 2.0;
        finalBayer += lerp(line0202, 3.0 - line0202, bc.y) / 3.0 * layerMult;
        finalDivisor += layerMult;
    }
    {
        float layerMult = 64.0;
        float2 bc = floor(pixel);
        bc = bc - floor(bc * 0.5) * 2.0;
        float line0202 = bc.x * 2.0;
        finalBayer += lerp(line0202, 3.0 - line0202, bc.y) / 3.0 * layerMult;
        finalDivisor += layerMult;
    }
    return finalBayer / finalDivisor;
}

// ===========================================================================
// Quality -> (Ray Resolution, Hit Refinement) per implementation. Every ladder
// is the reference's own budget, extended across the four tiers.
// ===========================================================================
void EFX_SSR_ResolveQuality(int quality, int impl, out int maxSteps, out int binarySteps)
{
    // TIER CONTRACT: Balanced (1) reproduces each reference's OWN default step count,
    // and the tiers scale around it. The previous ladders sat 20-97% BELOW those
    // defaults at Balanced (Stochastic 16 vs the stochastic reference's 32, Glossy 32 vs the glossy-blend reference's
    // 65, Conservative 8 vs the conservative-DDA reference's 256), and the visible result of too few steps is
    // step quantisation: the ray lands on a coarse grid of depth bands, which reads
    // as banded stripes along the reflection wherever geometry fills the screen
    // (near camera) and fades out as it shrinks with distance. Steps are the direct
    // cure, so the faithful budget is the floor, not the ceiling.
    if (impl == 0)      // Stochastic: the stochastic reference's MAX_STEPS 32 / BINARY_SEARCH_STEPS 4.
    {
        maxSteps = (quality == 0) ? 16 : ((quality == 1) ? 32 : ((quality == 2) ? 48 : 64));
        binarySteps = (quality == 0) ? 2 : ((quality == 1) ? 4 : 4);
    }
    else if (impl == 1) // Adaptive Thickness: the adaptive-thickness reference's 12 / 32 / 128, 2-iteration bisection.
    {
        maxSteps = (quality == 0) ? 12 : ((quality == 1) ? 32 : ((quality == 2) ? 64 : 128));
        binarySteps = 2;
    }
    else if (impl == 2) // Linear Trace: constant-stride mirror march (first hit wins; Quality and Ultra add the crossing bisection).
    {
        // Every tier differs: 16 / 32 / 32+4 / 32+4. Performance and Balanced
        // were identical (32 steps, no bisection at both) - a dead tier.
        maxSteps = (quality == 0) ? 16 : 32;
        binarySteps = (quality >= 2) ? 4 : 0;
    }
    else if (impl == 3) // Exponential: the exponential-stride reference's 20 steps / 3-4 refinements.
    {
        maxSteps = (quality == 0) ? 12 : ((quality == 1) ? 20 : ((quality == 2) ? 28 : 36));
        binarySteps = (quality == 0) ? 2 : ((quality == 1) ? 3 : ((quality == 2) ? 4 : 4));
    }
    else if (impl == 4) // Glossy Blend: the glossy-blend lineage's own 17 / 65 / 161 / 321 ladder (the lineage's preset 4 = 501 is not used - 321 is the highest tier that fits the real-time budget).
    {
        maxSteps = (quality == 0) ? 17 : ((quality == 1) ? 65 : ((quality == 2) ? 161 : 321));
        binarySteps = 0;
    }
    else                // Conservative DDA: the conservative-DDA reference's own 256-stride budget is the BALANCED tier.
    {
        maxSteps = (quality == 0) ? 128 : ((quality == 1) ? 256 : ((quality == 2) ? 384 : 512));
        binarySteps = 0;
    }
}

// ===========================================================================
// Shared hit-color fetch (the Roughness Cone Tracing control). Default path is
// the exact full-resolution backbuffer sample every reference uses (none of
// the six fetch mips); with cone tracing on AND the shared scene mip pyramid
// fresh, the hit color comes from the pyramid at the LOD matching the cone
// footprint. A stale pyramid falls back safely.
// DARK-PATCH FIX (D11): the previous build additionally applied an
// unconditional hit-DISTANCE LOD - distant hits sampled mip-averaged colors,
// which fed area-averaged dark radiance into exactly the receivers whose rays
// travel far across the screen (upper surfaces: floors, tabletops) and was the
// primary cause of the dark shadowy patches. The distance term is REMOVED:
// distance-driven averaging changes radiance, and a mirror reflection must
// never blur. The roughness cone is the physically correct blur and stays as
// the explicit opt-in.
// ===========================================================================
float3 EFX_SSR_FetchHitColor(float2 hitUV, float2 receiverUV, float pristineSource)
{
    // Source selection. Every reference samples the live back buffer, and that is
    // the consistent choice: the reflected world is the scene as rendered, so a
    // reflection is never brighter than what surrounds it. Sampling the pristine
    // pre-effect capture instead yields a cleaner reflection at the cost of that
    // consistency - it is available as an explicit control, defaulted off.
    // (The earlier build always sampled the pristine capture; on a frame that AO
    // and SSGI have already darkened, that made every reflection read as an
    // isolated over-bright patch - the "bleed" and "overblown" report.)
    float3 sceneColor = (pristineSource > 0.5)
        ? tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(hitUV), 0.0, 0.0)).rgb
        : EFX_SampleColor(hitUV).rgb;
    // ReflectionThreshold: dim source pixels below a luminance threshold toward
    // zero. Through the conservation composite a dimmed hit also loses blend
    // weight proportionally, so sub-threshold sources fade out of the reflection
    // gracefully instead of painting dark radiance. Default 0 = bit-identical.
    if (EFX_SSR_ReflectionThreshold > 0.0)
    {
        float hitLuma = EFX_Luma(sceneColor);
        if (hitLuma < EFX_SSR_ReflectionThreshold)
            sceneColor *= saturate(hitLuma / max(EFX_SSR_ReflectionThreshold, 1.0e-4));
    }
    // Optional luminance bound relative to the receiving surface (0 = off, the
    // reference behaviour). Bounds the bleed a much brighter reflecting region
    // otherwise spreads across the receiver, and the amplification Intensity adds.
    if (EFX_SSR_SourceClamp > 0.0)
    {
        float3 receiverColor = EFX_SampleColor(receiverUV).rgb;
        float receiverLuma = max(EFX_Luma(receiverColor), 1.0e-3);
        float hitLuma = max(EFX_Luma(sceneColor), 0.0);
        float bound = receiverLuma * EFX_SSR_SourceClamp;
        if (hitLuma > bound) sceneColor *= bound * rcp(max(hitLuma, 1.0e-4));
    }
    // Roughness cone tracing (opt-in): the LOD is the cone footprint at the hit
    // - the physically correct blur for rough reflections, which a mirror never
    // triggers. No distance term (see the header note above).
    if (EFX_SSR_ConeTracing == 1 && EFX_RT_SceneMipsFresh((float)EFX_SSR_FrameCount))
    {
        float hitScreenDist = length(hitUV - receiverUV) * max((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
        float rough2 = EFX_SSR_Roughness * EFX_SSR_Roughness;
        float coneLod = clamp(log2(max(hitScreenDist * rough2 * 4.0, 1.0)), 0.0, 5.0);
        if (coneLod > 0.0)
            return tex2Dlod(EFX_RT_SceneMipsLinear, float4(EFX_ClampUV(hitUV), 0.0, coneLod)).rgb;
    }
    return sceneColor;
}

// ===========================================================================
// Shared march setup, built once per pixel in the Estimate pass. Every core
// receives the SAME validated receiver state (single source of truth), and the
// explicit normalized/metric reach fields are filled by the named conversions.
// ===========================================================================
struct EFX_SSR_TraceSetup
{
    float2 uv;
    float3 startPos;
    float3 viewDir;          // receiver -> camera (unit)
    float3 normal;           // outward, TOWARD the camera (unit)
    float  centerDepth;      // normalized linearized depth
    float  depthEdgeMask;    // resolved in uniform control flow (fwidth)
    float  tanV;
    float  tanH;
    float  nearRatio;
    float  diffRatio;
    int    maxSteps;
    int    binarySteps;
    float  rayInc;           // the quality tier's OWN stride growth (Glossy; frozen before any adaptive reduction)
    float  rayLengthScale;   // Ray Length / neutral (each core's native reach law)
    float  roughness;
    float  surfaceGate;      // 0 = receiver rejected by Surface Target Mode
    float  pristineSource;   // 1 = sample the framework's pristine capture
    float  accumulating;     // 1 = a temporal history is being resolved this frame
    float  thicknessScale;   // shared multiplier on this core's own acceptance band
    float  scatterScale;     // ray-scatter amplitude (reduced with no accumulation)
    float2 pixel;            // SV_Position.xy (per-pixel phase sources)
};

struct EFX_SSR_TraceResult
{
    float3 radiance;
    float  confidence;
    float2 hitUV;
    float  normalizedDistance;
    float  metricDistance;
    float  edgeAttenuation;
    float  hit;
    float  skyFallback;
    float  miss;
};

EFX_SSR_TraceResult EFX_SSR_TraceResultEmpty()
{
    EFX_SSR_TraceResult result;
    result.radiance = 0.0.xxx;
    result.confidence = 0.0;
    result.hitUV = 0.0.xx;
    result.normalizedDistance = 0.0;
    result.metricDistance = 0.0;
    result.edgeAttenuation = 0.0;
    result.hit = 0.0;
    result.skyFallback = 0.0;
    result.miss = 1.0;
    return result;
}

void EFX_SSR_TraceResultFinalize(inout EFX_SSR_TraceResult result)
{
    result.radiance = max(result.radiance, 0.0.xxx);
    result.confidence = saturate(result.confidence);
    result.hitUV = EFX_ClampUV(result.hitUV);
    result.normalizedDistance = max(result.normalizedDistance, 0.0);
    result.metricDistance = max(result.metricDistance, 0.0);
    result.edgeAttenuation = saturate(result.edgeAttenuation);
    result.hit = saturate(result.hit);
    result.skyFallback = saturate(result.skyFallback);
    result.miss = saturate(result.miss);
}

// ===========================================================================
// Implementation 0 - Stochastic SSR.
//   Lineage: the stochastic-lineage jittered mirror march. 1:1 - jittered
//   mirror direction, negative origin bias, dynamic two-layer thickness,
//   binary refinement, edge + distance fade.
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_TraceStochastic(EFX_SSR_TraceSetup s, float2 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    // Surface Target: the gate arrives pre-folded into the published region, so
    // this core pays one comparison instead of a masked multiply per hit. That is
    // the optimal-performance form of the reference's orientationIntensity, which
    // it applies as a finalMask multiplier; the visible result is identical
    // because the region factor scales the whole composite layer.
    if (s.surfaceGate <= 0.0) return result;
    // REFERENCE: dynamicRayLengthNormalized = min(RAY_LENGTH_SCALE * depth, 1.0 - depth).
    // The shared slider is the SCALE (D1), so the shipped default reproduces
    // RAY_LENGTH_SCALE = 9 exactly.
    float dynamicRayLengthNormalized = min(SSR_STOCHASTIC_RAY_LENGTH_SCALE * s.rayLengthScale * s.centerDepth,
                                           1.0 - s.centerDepth);
    if (dynamicRayLengthNormalized <= SSR_EPSILON) return result;
    // Loop-invariant: the hit-test gate threshold depends only on the ray
    // reach and a compile-time constant, never on the march step - hoisted
    // beside the step size instead of being re-derived per hit candidate
    // (bit-identical value).
    const float gateThreshold = dynamicRayLengthNormalized * SSR_STOCHASTIC_GATE_FRACTION;
    float stepSize = dynamicRayLengthNormalized / float(max(s.maxSteps, 1));
    float3 mirrorDir = reflect(-s.viewDir, s.normal);
    if (dot(mirrorDir, mirrorDir) < SSR_MIRROR_VALID_EPSILON) return result;

    // REFERENCE: jitterN = normalize(normal + float3((noise*2-1) * ROUGHNESS * 0.2, 0.0)).
    // Roughness reaches the surface through TWO channels here, as it does in the
    // reference: the reflection-normal jitter below, and the exponential core's
    // stride modulation. The shared filter also widens with it, so the control has
    // a visible effect on this implementation rather than only retiming the march.
    float3 jitterN = normalize(s.normal + float3((noise * 2.0 - 1.0) * (s.roughness * s.scatterScale * SSR_STOCHASTIC_JITTER_SCALE), 0.0));
    float3 rayDir = reflect(-s.viewDir, jitterN);
    if (dot(rayDir, s.normal) < 0.0) rayDir = mirrorDir;

    // REFERENCE: biasedOffset = RAY_ORIGIN_BIAS + (depth * RAY_ORIGIN_BIAS * 0.01);
    //            biasedStartPos = StartPos - (normal * biasedOffset);
    // The negative bias lifts the origin along the outward normal, so the first
    // sample cannot band-hit the receiver's own surface.
    float biasedOffset = SSR_STOCHASTIC_ORIGIN_BIAS + (s.centerDepth * SSR_STOCHASTIC_ORIGIN_BIAS * SSR_STOCHASTIC_BIAS_DEPTH_SCALE);
    float3 biasedStartPos = s.startPos - (s.normal * biasedOffset);
    // STRIDE PHASE. The stochastic reference jitters the start offset and the per-step advance by a
    // uniform [0,1) phase on the assumption that its temporal blend averages them.
    // With accumulation off there is nothing to average, so that jitter IS the grain
    // and it modulates the stride into visible bands on magnified (near) geometry.
    // Held at the midpoint the march becomes a deterministic equal-stride advance -
    // the linear-trace reference's behaviour - and only the roughness jitter remains.
    float jitterAmp = clamp(EFX_SSR_StrideJitter, 0.0, 1.0);
    float phaseStart = (s.accumulating > 0.5) ? lerp(0.5, noise.x, jitterAmp) : 0.5;
    float phaseStep = (s.accumulating > 0.5) ? lerp(0.5, noise.y, jitterAmp) : 0.5;
    float t = stepSize * phaseStart;

    float3 spec = 0.0.xxx;
    bool hitFound = false;
    float distanceRatio = 0.0;
    float2 finalUV = 0.0.xx;

    [loop] for (int i = 0; i < s.maxSteps; i++)
    {
        if (t >= dynamicRayLengthNormalized) break;
        float3 currentPos = biasedStartPos + rayDir * t;
        float2 hitUV = EFX_SSR_ViewSpaceToUV(currentPos, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
        if (EFX_SSR_IsOOB(hitUV)) break;

        float sceneDepth = EFX_SampleDepth(hitUV);
        // Use a positive if-guard instead of a dynamic `continue` (fxc X3511
        // safety for [loop] shaders — break/continue inside a [loop] can be
        // rejected at runtime even when the offline compile passes). When
        // sceneDepth exceeds the receiver cutoff, advance by a full stride and
        // skip the per-step hit test; otherwise run the hit test and the
        // phase-adjusted advance.
        if (sceneDepth <= SSR_DEPTH_BOUNDARY)
        {
            float3 scenePos = EFX_SSR_UVToViewSpace(hitUV, sceneDepth, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
            float depthDiff = currentPos.z - scenePos.z;

            if (depthDiff > 0.0) // REFERENCE: passed behind the surface.
            {
                float extraThickness = (t > gateThreshold) ? SSR_STOCHASTIC_EXTRA_THICKNESS : 0.0;
                float dynamicThickness = ((currentPos.z * SSR_STOCHASTIC_THICKNESS_SCALE) + extraThickness) * s.thicknessScale;
                if (depthDiff < dynamicThickness)
                {
                    float bsT = t;
                    float bsStep = stepSize;
                    float3 bsPos = currentPos;
                    float2 bsUV = hitUV;
                    float3 bsScenePos = scenePos;
                    [loop] for (int j = 0; j < s.binarySteps; j++)
                    {
                        bsStep *= 0.5;
                        bsT += (bsPos.z > bsScenePos.z) ? -bsStep : bsStep;
                        bsPos = biasedStartPos + rayDir * bsT;
                        bsUV = EFX_SSR_ViewSpaceToUV(bsPos, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
                        bsScenePos = EFX_SSR_UVToViewSpace(bsUV, EFX_SampleDepth(bsUV), s.tanV, s.tanH, s.nearRatio, s.diffRatio);
                    }
                    // REFERENCE: abs(finalDepthDiff) < (pos.z * 0.01 + 0.01).
                    if (abs(bsPos.z - bsScenePos.z) < bsPos.z * SSR_STOCHASTIC_REFINE_SLOPE + SSR_STOCHASTIC_REFINE_FLOOR)
                    {
                        hitFound = true;
                        distanceRatio = bsT / dynamicRayLengthNormalized;
                        finalUV = bsUV;
                        break;
                    }
                }
            }
            t += stepSize * phaseStep;
        }
        else
        {
            t += stepSize;
        }
    }

    if (hitFound)
    {
        float3 hitColor = EFX_SSR_FetchHitColor(finalUV, s.uv, s.pristineSource);
        float2 edgeFadeUV = abs(finalUV * 2.0 - 1.0);
        float edgeFade = saturate(1.0 - max(edgeFadeUV.x, edgeFadeUV.y));
        edgeFade = smoothstep(0.0, SSR_STOCHASTIC_EDGE_FADE_WIDTH, edgeFade);
        float maxDistFade = pow(saturate(1.0 - distanceRatio), SSR_TAIL_FEATHERING + SSR_EPSILON);
        float mask = maxDistFade * edgeFade;
        // UNMASKED radiance: the trace mask travels as `confidence` and becomes the
        // composite's blend weight, so the reflection replaces the surface in
        // proportion to its coverage instead of being added in proportion to its
        // brightness.
        spec = hitColor;
        result.confidence = mask;
        result.edgeAttenuation = edgeFade;
    }
    result.radiance = spec;
    result.hitUV = finalUV;
    result.normalizedDistance = distanceRatio * dynamicRayLengthNormalized;
    result.metricDistance = EFX_SSR_NormalizedToMetricDepth(result.normalizedDistance);
    result.hit = hitFound ? 1.0 : 0.0;
    result.skyFallback = 0.0;
    result.miss = hitFound ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Implementation 1 - Adaptive Thickness SSR.
// Reference: the adaptive-thickness reference's PS_TraceRays + its RT_TraceRay (linear
// branch). 1:1 - head-on rejection, K = 1/z interpolation over the march
// segment, grazing-compensated thickness floored by the local z travel,
// consecutive-miss termination, 2-iteration joint UV/K bisection.
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_TraceAdaptiveThickness(EFX_SSR_TraceSetup s, float2 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    if (s.surfaceGate <= 0.0) return result; // Surface Target (folded into the region)
    // REFERENCE: TraceRay2D(r, steps, SSR_MAX_DIST, ...). SSR_MAX_DIST is in
    // normalized depth units (the reference's own space) and is NOT clamped:
    // the reference bounds the march only through the in-loop screen break
    // (`any(currUV < 0) || any(currUV > 1)`), and a depth-domain clamp of the
    // segment end would truncate every ray by (1 - depth) - the previous port's
    // clamp bound on EVERY ray at default settings, cutting the K-range a
    // grazing ray covers by ~80% and making Ray Length inert above ~0.005.
    float maxDist = SSR_ADAPTIVE_MAX_DIST * s.rayLengthScale;
    if (maxDist <= SSR_EPSILON) return result;
    float3 mirrorDir = reflect(-s.viewDir, s.normal);
    if (dot(mirrorDir, mirrorDir) < SSR_MIRROR_VALID_EPSILON) return result;

    // REFERENCE: EnableRayJitter -> blue-noise jitter of the reflection normal.
    float3 jitterN = normalize(s.normal + float3((noise * 2.0 - 1.0) * (s.roughness * s.scatterScale * SSR_ADAPTIVE_JITTER_SCALE), 0.0));
    float3 rayDir = reflect(-s.viewDir, jitterN);
    if (dot(rayDir, s.normal) < 0.0) rayDir = mirrorDir;

    // REFERENCE: r.origin += r.direction * (0.0005 + (depth * 0.02)).
    float3 origin = s.startPos + rayDir * (SSR_ADAPTIVE_ORIGIN_BIAS_BASE + s.centerDepth * SSR_ADAPTIVE_ORIGIN_BIAS_DEPTH);
    // REFERENCE: if (dot(viewDir, normal) > 0.9 || r.direction.z < 0.0) reject.
    // This projection's normal points toward the camera, which is exactly the
    // reference's convention, so the test ports verbatim.
    if (dot(s.viewDir, s.normal) > SSR_ADAPTIVE_HEAD_ON_LIMIT || rayDir.z < 0.0) return result;

    float3 endPos = origin + rayDir * maxDist;
    float2 startUV = EFX_SSR_ViewSpaceToUV(origin, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
    float2 endUV = EFX_SSR_ViewSpaceToUV(endPos, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
    float startK = 1.0 / max(abs(origin.z), 1e-10);
    float endK = 1.0 / max(abs(endPos.z), 1e-10);
    float2 deltaUV = endUV - startUV;
    float deltaK = endK - startK;
    float stepSize = 1.0 / float(max(s.maxSteps, 1));
    float2 stepUV = deltaUV * stepSize;
    float stepK = deltaK * stepSize;
    // REFERENCE: `if (dot(deltaUV, deltaUV) < 0.0001) return false;` - the
    // degenerate-ray guard, verbatim (deltaUV is [0,1]-normalized UV in both
    // shaders, so the threshold transfers unchanged: ||deltaUV|| < 0.01).
    if (dot(deltaUV, deltaUV) < SSR_ADAPTIVE_DEGENERATE_EPSILON) return result;

    // REFERENCE: RT_GetThickness -> thicknessThreshold * (1/max(NdotV,0.2)) * edgeMask.
    float NdotV = max(abs(dot(s.normal, s.viewDir)), SSR_ADAPTIVE_NDOTV_FLOOR);
    float baseThickness = (SSR_ADAPTIVE_THICKNESS_THRESHOLD / NdotV) * s.depthEdgeMask * s.thicknessScale;

    // REFERENCE: EnableRayJitter -> a per-pixel jitter of the march's start
    // phase (t0 = stepSize * ray_jitter). The port routes the shared Stride
    // Jitter control as its amplitude: 1 is the reference's ON default, 0 holds
    // the phase at the midpoint. Frame-stable (the shared phase only advances
    // while a history averages it), so there is no shimmer at any setting.
    float jitterAmp = clamp(EFX_SSR_StrideJitter, 0.0, 1.0);
    float t0 = stepSize * lerp(0.5, noise.x, jitterAmp);
    float2 currUV = startUV + deltaUV * t0;
    float currK = startK + deltaK * t0;
    float prevRayDepth = 1.0 / max(abs(currK - stepK), 1e-10);

    bool hitFound = false;
    float2 hitUV = 0.0.xx;
    int consecutiveMisses = 0;
    // REFERENCE: static const int MAX_MISSES = 4.
    [loop] for (int i = 0; i < s.maxSteps; i++)
    {
        if (any(currUV < 0.0) || any(currUV > 1.0)) break;
        float rayDepth = 1.0 / max(currK, 1e-10);
        // The march works in the isotropic space; the sample must be expressed in
        // it too before the two are subtracted (one conversion, here).
        float sceneDepth = EFX_SSR_DepthToSpace(EFX_SampleDepth(currUV), s.nearRatio, s.diffRatio);
        float depthDiff = rayDepth - sceneDepth;
        float rayStepSizeZ = abs(rayDepth - prevRayDepth);
        // REFERENCE: adaptiveThickness = max(thickness, rayStepSizeZ * 1.5) * (1 + rayDepth * 0.2).
        float adaptiveThickness = max(baseThickness, rayStepSizeZ * SSR_ADAPTIVE_STEP_THICKNESS_SCALE)
                                * (1.0 + rayDepth * SSR_ADAPTIVE_RAY_DEPTH_SCALE);

        if (depthDiff > 0.0 && depthDiff < adaptiveThickness)
        {
            consecutiveMisses = 0;
            // REFERENCE: 2-iteration UV-space bisection. The tested K is the
            // midpoint of the CURRENT bracket (the reference re-derives a fixed
            // K; the bracket form is the correct reconstruction of the same
            // search and is what its own comment describes).
            float2 loUV = currUV - stepUV;
            float2 hiUV = currUV;
            float kLo = currK - stepK;
            float kHi = currK;
            [unroll] for (int j = 0; j < 4; ++j)
            {
                if (j < s.binarySteps)
                {
                    float2 midUV = (loUV + hiUV) * 0.5;
                    float midK = (kLo + kHi) * 0.5;
                    float midRayDepth = 1.0 / max(abs(midK), 1e-10);
                    // The bracket test must compare like with like: midRayDepth is a
                    // space coordinate, the sample is a normalized depth.
                    float midSceneDepth = EFX_SSR_DepthToSpace(EFX_SampleDepth(midUV), s.nearRatio, s.diffRatio);
                    if (midRayDepth > midSceneDepth) { hiUV = midUV; kHi = midK; }
                    else                                     { loUV = midUV; kLo = midK; }
                }
            }
            hitUV = hiUV;
            hitFound = true;
            break;
        }
        if (depthDiff > adaptiveThickness)
        {
            consecutiveMisses++;
            if (consecutiveMisses >= SSR_ADAPTIVE_MAX_MISSES) break;
        }
        else consecutiveMisses = 0;
        prevRayDepth = rayDepth;
        currUV += stepUV;
        currK += stepK;
    }

    // REFERENCE: finalMask = reflectionAlpha * fresnelFade * orientationIntensity,
    // where fresnelFade = max(0, dot(-viewDir, rayDir))^2. The composite owns
    // Fresnel, so only the reference's own grazing term is folded here - and the
    // reference applies it to the validated hit only.
    float fresnelFadeNV = max(0.0, dot(-s.viewDir, rayDir));
    float fresnelFade = fresnelFadeNV * fresnelFadeNV;

    float3 spec = 0.0.xxx;
    float mask = 0.0;
    float hitDistance = 0.0;
    float2 resultUV = hitUV;
    if (hitFound)
    {
        float3 hitColor = EFX_SSR_FetchHitColor(hitUV, s.uv, s.pristineSource);
        // REFERENCE: distFactor saturate(1 - length(hitPos - viewPos)/SSR_DIST_FADE)
        // with SSR_DIST_FADE = 10. The reference measures that length in its own
        // normalized-depth space, so the port uses the same space (no conversion).
        float3 hitPos = EFX_SSR_UVToViewSpace(hitUV, EFX_SampleDepth(hitUV), s.tanV, s.tanH, s.nearRatio, s.diffRatio);
        float distFactor = saturate(1.0 - length(hitPos - s.startPos) / SSR_ADAPTIVE_DIST_FADE);
        hitDistance = length(hitPos - s.startPos);
        // REFERENCE: depthFade = saturate((FadeDistance - depth)/FadeDistance)^2.
        float depthFade = saturate((SSR_ADAPTIVE_FADE_DISTANCE - s.centerDepth) / SSR_ADAPTIVE_FADE_DISTANCE);
        depthFade *= depthFade;
        float2 edgeDist = min(hitUV, 1.0 - hitUV);
        float screenFade = smoothstep(0.0, SSR_ADAPTIVE_EDGE_MASK_FLOOR, min(edgeDist.x, edgeDist.y));
        // REFERENCE: finalMask = reflectionAlpha * fresnelFade * orientationIntensity.
        // The reference's orientationIntensity is the Surface Target gate; here the
        // shared gate is folded into the published region (one place, one cost),
        // which scales this whole layer identically.
        mask = distFactor * depthFade * screenFade * fresnelFade;
        spec = hitColor;
    }
    result.radiance = spec;
    result.confidence = mask;
    result.hitUV = resultUV;
    result.normalizedDistance = hitDistance;
    result.metricDistance = EFX_SSR_NormalizedToMetricDepth(hitDistance);
    result.edgeAttenuation = saturate(mask);
    result.hit = hitFound ? 1.0 : 0.0;
    result.skyFallback = 0.0;
    result.miss = hitFound ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Implementation 2 - Linear Trace SSR.
// Reference: the linear-trace reference's trace function. Constant linear march in the
// reference's own projection, positive-z guard, perspective-scaled step,
// first valid depth-band hit, first hit wins.
//   Documented deviation (D5): the acceptance band is floored by the stride's
//   own z travel. The reference's bare `DepthThickness * z` is thinner than its
//   own stride, so it steps clean over most crossings; every other reference
//   makes its band stride-consistent, and this restores that property without
//   changing the methodology (constant stride, first hit wins).
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_TraceLinear(EFX_SSR_TraceSetup s, float2 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    if (s.surfaceGate <= 0.0) return result; // Surface Target (folded into the region)
    // REFERENCE: reflectDir = reflect(normalize(viewPos), normal); if (z <= 0) return.
    float3 eyedir = -s.viewDir;
    float3 reflectDir = reflect(eyedir, s.normal);
    if (reflectDir.z <= 0.0) return result;

    // The reference is mirror-only; Roughness applies the shared light jitter so
    // the control is functional here too (bounded so it cannot reverse the ray).
    if (s.roughness > 0.0)
    {
        float3 jitterN = normalize(s.normal + float3((noise * 2.0 - 1.0) * (s.roughness * s.scatterScale * SSR_LINEAR_JITTER_SCALE), 0.0));
        float3 jitterDir = reflect(eyedir, jitterN);
        if (dot(jitterDir, s.normal) > 0.0 && jitterDir.z > 0.0) reflectDir = jitterDir;
    }

    // REFERENCE: rayPos += reflectDir * RayStepSize * (viewPos.z * 2.0). The
    // reference's RayStepSize is the Ray Length neutral constant; the scale
    // multiplier applies the slider exactly once, the same constant x scale
    // law every other core uses (the former raw-RayLength form multiplied the
    // slider in twice - a quadratic reach response that only matched the
    // linear law at the neutral default).
    float stepBase = SSR_RAY_LENGTH_NEUTRAL * s.rayLengthScale * (s.startPos.z * SSR_LINEAR_STEP_SCALE);
    if (stepBase <= SSR_EPSILON) return result;
    float3 rayPos = s.startPos;
    float3 prevPos = s.startPos;
    float3 hitColor = 0.0.xxx;
    float hitAlpha = 0.0;
    float2 hitUV = s.uv;
    float hitDistance = 0.0;
    // The stride's own z travel is the reference band's floor (D5).
    float strideZ = abs(stepBase * reflectDir.z);

    [loop] for (int i = 0; i < s.maxSteps; i++)
    {
        prevPos = rayPos;
        rayPos += reflectDir * stepBase;
        float2 sampleUV = EFX_SSR_ViewSpaceToUV(rayPos, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
        if (all(sampleUV >= 0.0) && all(sampleUV <= 1.0))
        {
            float sampleDepthRaw = EFX_SampleDepth(sampleUV);
            if (sampleDepthRaw > SSR_LINEAR_DEPTH_MIN && sampleDepthRaw < SSR_LINEAR_DEPTH_MAX)
            {
                float sampleDepth = EFX_SSR_DepthToSpace(sampleDepthRaw, s.nearRatio, s.diffRatio);
                float diffFromBand = rayPos.z - sampleDepth;
                // REFERENCE: DepthThickness * rayPos.z, floored by the stride (D5).
                float thickness = max(SSR_LINEAR_DEPTH_THICKNESS * rayPos.z, strideZ * SSR_LINEAR_BAND_STRIDE_SCALE) * s.thicknessScale;
                if (diffFromBand > 0.0 && diffFromBand < thickness)
                {
                    hitUV = sampleUV;
                    // QUALITY REFINEMENT (surpass, Quality/Ultra tiers): bisect
                    // the crossing between the last in-front sample (prevPos)
                    // and the first behind-band sample, using the band test as
                    // the predicate. The constant stride, the band law and the
                    // first-hit semantics are untouched - this only locates the
                    // crossing between the two samples instead of quantizing it
                    // to a full stride.
                    [unroll] for (int j = 0; j < 4; ++j)
                    {
                        if (j < s.binarySteps)
                        {
                            float3 mid = (prevPos + rayPos) * 0.5;
                            float2 midUV = EFX_SSR_ViewSpaceToUV(mid, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
                            float midDepth = EFX_SSR_DepthToSpace(EFX_SampleDepth(midUV), s.nearRatio, s.diffRatio);
                            if (mid.z - midDepth > 0.0)
                            {
                                rayPos = mid;   // still behind: keep bisecting toward prevPos
                                hitUV = midUV;
                            }
                            else prevPos = mid; // in front: advance the bracket
                        }
                    }
                    hitColor = EFX_SSR_FetchHitColor(hitUV, s.uv, s.pristineSource);
                    // REFERENCE: hitColor.a = 1 - (i / 32) - the distance proxy.
                    hitAlpha = 1.0 - (float(i) / SSR_LINEAR_STEP_COUNT);
                    hitDistance = length(rayPos - s.startPos);
                    break;
                }
            }
        }
    }

    result.radiance = hitColor;
    result.confidence = hitAlpha;
    result.hitUV = hitUV;
    result.normalizedDistance = hitDistance;
    result.metricDistance = EFX_SSR_NormalizedToMetricDepth(hitDistance);
    result.edgeAttenuation = hitAlpha;
    result.hit = (hitAlpha > 0.0) ? 1.0 : 0.0;
    result.miss = (hitAlpha > 0.0) ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Implementation 3 - Exponential Trace SSR.
// Reference: the exponential-stride reference's PS_SSR. Bayer-style phase, grazing-aware exponential
// stride, signed acceptance band, loop-reset refinement, last-valid-UV
// restoration, reference graze/distance fade.
//   Unit boundary: the reference's positions, steps and acceptance band are
//   metric. The port converts the step ONCE through
//   EFX_SSR_MetricToNormalizedDepth; the band is compared in normalized units
//   because both sides are normalized after that conversion.
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_TraceExponential(EFX_SSR_TraceSetup s, float2 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    if (s.surfaceGate <= 0.0) return result; // Surface Target (folded into the region)
    float rayInc = SSR_EXPONENTIAL_RAY_INC;
    float acceptRange = SSR_EXPONENTIAL_ACCEPT_RANGE;
    // REFERENCE: jitter amount = SSR_JITTER_AMOUNT (default 0.25, a fixed UI
    // uniform). The shared Roughness control raises it above the suite's own
    // default (compensated at the setup so the shipped state is exactly 0.25),
    // keeping the control functional for this core without shifting the
    // reference default.
    float jitterAmt = SSR_EXPONENTIAL_JITTER_BASE + max(s.roughness - SSR_EXPONENTIAL_JITTER_NEUTRAL, 0.0) * SSR_EXPONENTIAL_JITTER_ROUGHNESS;
    // D9 FUSION: the reference's per-pixel phase is a frame-stable Bayer value
    // (`jitter = bayer(vpos, 3) - 0.5`); the shared stratified phase replaces
    // the decorrelation source while the Bayer term keeps modulating the
    // stride. The fused term averages the two sources, keeping the reference's
    // exact +/-0.5 amplitude.
    float bayer = EFX_SSR_Bayer4x4(s.pixel) - 0.5;
    float phase = noise.x - 0.5;
    float stridePhase = 0.5 * (bayer + phase);

    float3 eyedir = -s.viewDir;
    float3 mirrorDir = reflect(eyedir, s.normal);
    if (dot(mirrorDir, mirrorDir) < SSR_MIRROR_VALID_EPSILON) return result;

    // REFERENCE: rcp(1e-3 + saturate(1 - dot(ray.dir, scene.eyedir))).
    float grazing = 1.0 / (SSR_EXPONENTIAL_GRAZING_FLOOR + saturate(1.0 - dot(mirrorDir, eyedir)));
    // REFERENCE: ray.step = (0.2 + 0.05*jitter*JITTER_AMOUNT) * sqrt(depth) * grazing.
    // scene.depth is the normalized depth; the step lands in metric units in the
    // reference (it is added to metric positions), so it is converted once here.
    float metricStep = (SSR_EXPONENTIAL_STEP_BASE + SSR_EXPONENTIAL_STEP_JITTER * stridePhase * jitterAmt)
                     * sqrt(max(s.centerDepth, 0.0)) * grazing;
    metricStep *= s.rayLengthScale;
    float step = max(EFX_SSR_MetricToNormalizedDepth(metricStep), SSR_EXPONENTIAL_STEP_FLOOR);
    float3 rayPos = s.startPos + mirrorDir * step;

    bool hit = false;
    float2 hitUV = s.uv;
    float2 lastTraceUV = s.uv;
    int numRefines = s.binarySteps;
    int k = 0;

    [loop] for (int j = 0; j < s.maxSteps; j++)
    {
        float2 traceUV = EFX_SSR_ViewSpaceToUV(rayPos, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
        if (EFX_SSR_IsOOB(traceUV)) break;
        // Only in-bounds positions may seed the refinement fallback (a clamped
        // border texel would bleed the screen edge into the reflection).
        lastTraceUV = traceUV;
        float sceneZ = EFX_SampleDepth(traceUV);
        float3 scenePos = EFX_SSR_UVToViewSpace(traceUV, sceneZ, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
        float errorZ = scenePos.z - rayPos.z;

        // REFERENCE: error.z < 0 && error.z > -SSR_ACCEPT_RANGE * ray.step.
        if (errorZ < 0.0 && errorZ > -acceptRange * step * s.thicknessScale)
        {
            if (k < numRefines)
            {
                // REFERENCE resets its loop counter (`j = 0`) so the refinement
                // schedule always has the full step budget; the for-loop's
                // post-increment makes j = -1 the equivalent reset.
                j = -1;
                step /= rayInc;
                rayPos -= mirrorDir * step;
                step *= rayInc / float(max(s.maxSteps, 1));
                k++;
            }
            else
            {
                hit = true;
                hitUV = traceUV;
                break;
            }
        }
        rayPos += mirrorDir * step;
        step *= rayInc;
    }
    // REFERENCE: trace.hit = (k != 0) - a refinement implies an initial
    // intersection, and the sample position is the last traced one.
    if (k > 0) hitUV = lastTraceUV;
    hit = hit || (k > 0);

    float3 spec = 0.0.xxx;
    float mask = 0.0;
    float normalizedDistance = 0.0;
    if (hit)
    {
        float3 hitColor = EFX_SSR_FetchHitColor(hitUV, s.uv, s.pristineSource);
        // REFERENCE: fade = saturate(dot(scene.eyedir, ray.dir)) *
        //                    saturate(1 - dot(-scene.eyedir, scene.normal)).
        // CONVENTION AUDIT (the old D2 premise corrected): the reference's
        // reconstructed normals point TOWARD the camera - the same physical
        // convention as this file's (its cross(Δy, Δx) in a y-down chart, and
        // its Schlick term only functions with NdotV >= 0) - so NO sign flip
        // applies: the faithful translation of dot(-eyedir, normal) is
        // dot(viewDir, normal) = NdotV, and the factor is the reference's own
        // graze fade 1 - NdotV (0 on head-on receivers, 1 at grazing - exactly
        // where SSR is visible). The previous `1 + NdotV` form was identically
        // 1 on every front-facing receiver, which deleted the reference's
        // graze fade and over-brightened head-on receivers by up to ~7.5x.
        float fade = saturate(dot(eyedir, mirrorDir)) * saturate(1.0 - dot(s.viewDir, s.normal));
        // REFERENCE applies Schlick inside the trace; the shared composite owns
        // Fresnel, so the trace contributes the reference's graze/distance term
        // only (mathematically identical placement, one application).
        mask = fade;
        spec = hitColor;
        normalizedDistance = length(rayPos - s.startPos);
    }
    result.radiance = spec;
    result.confidence = mask;
    result.hitUV = hitUV;
    result.normalizedDistance = normalizedDistance;
    result.metricDistance = EFX_SSR_NormalizedToMetricDepth(normalizedDistance);
    result.edgeAttenuation = mask;
    result.hit = hit ? 1.0 : 0.0;
    result.miss = hit ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Implementation 4 - Glossy Blend SSR.
// Reference: the glossy-blend reference's RayMarch + DoRayMarch.
//   rdir = lerp(mirror, uniform hemisphere dir,
//               pow(1 - (0.5*cos(raybias*PI) + 0.5), rsqrt(InvTonemapper(roughness))));
//   exponential stride from `(1 + noise*STEPNOISE) * position.z * 0.01`,
//   hit band `Check < bias && Check > -RAYDEPTH * max(steplength, 1)`.
//   verbatim - including its two quirks: the hemisphere draw is THREE
//   decorrelated channels (cube-uniform projected to the sphere, so the lobe
//   carries toward/away-camera energy), and the lerped direction is NOT
//   renormalized (a mid-blend ray takes shortened strides, down to cos(theta/2)
//   of the mirror stride - the previous port's renormalization and 2-channel
//   screen-plane ring were both silent methodology changes).
//   Unit boundary: position.z / steplength / the one-metre floor are metric in
//   the reference; every term is converted once through the named helpers.
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_TraceGlossyBlend(EFX_SSR_TraceSetup s, float4 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    if (s.surfaceGate <= 0.0) return result; // Surface Target (folded into the region)
    float3 eyedir = -s.viewDir;
    float3 mirrorDir = reflect(eyedir, s.normal);
    if (dot(mirrorDir, mirrorDir) < SSR_MIRROR_VALID_EPSILON) return result;

    // REFERENCE: raydirR = normalize(noise*2 - 1); if (dot(raydirR, Normal) > 0) raydirR *= -1.
    // THREE decorrelated channels (the reference draws a float3; the stride
    // phase below draws from a fourth, independent channel exactly as the
    // reference feeds its march IGNoise separately from the direction noise).
    // The reference's normal points away from the camera and the draw is
    // rejected when it points into the surface's far hemisphere; with this
    // file's camera-facing normal the same rule is `dot(raydirR, normal) < 0`.
    float3 drawVec = noise.xyz * 2.0 - 1.0;
    float drawLen = dot(drawVec, drawVec);
    float3 randomDir = (drawLen > 0.0) ? drawVec * rsqrt(drawLen) : float3(0.0, 0.0, 1.0);
    if (dot(randomDir, s.normal) < 0.0) randomDir = -randomDir;

    // REFERENCE: raybias = dot(raydirG, raydirR);
    //            weight = pow(1 - (0.5*cos(raybias*PI) + 0.5), rsqrt(InvTonemapper(roughness))).
    // Lobe Roughness override (consistent alpha = roughness^2 semantics across
    // the implementations). At 0 (the default) it drives the lobe shape
    // through the reference's InvTonemapper formulation
    // (bit-identical); above 0, this control overrides the lobe shape for the
    // Glossy Blend only - other implementations are unaffected.
    float lobeRoughness = (EFX_SSR_LobeRoughness > 0.0) ? EFX_SSR_LobeRoughness : s.roughness;
    float raybias = dot(mirrorDir, randomDir);
    float invTonemapper = lobeRoughness / max(SSR_GLOSSY_INV_TONEMAPPER_FLOOR - lobeRoughness, SSR_GLOSSY_INV_TONEMAPPER_DENOM_FLOOR);
    float exponent = rsqrt(max(invTonemapper, SSR_GLOSSY_EXPONENT_FLOOR));
    float blendWeight = (lobeRoughness > 0.0)
        ? pow(saturate(1.0 - (0.5 * cos(raybias * SSR_PI) + 0.5)), exponent)
        : 0.0;
    // REFERENCE: raydir = lerp(raydirG, raydirR, weight) - NOT renormalized
    // (the shortened mid-blend direction is part of the methodology: it takes
    // proportionally shorter strides, concentrating rough-lobe samples near
    // the origin exactly as the reference's march does).
    float3 rayDir = lerp(mirrorDir, randomDir, saturate(blendWeight));

    // REFERENCE: bias = -position.z * rcp(FAR_PLANE) - a normalized-depth form,
    // compared against a METRIC Check. Converting the whole band to normalized
    // units (bias and floor alike) preserves the same physical window. The
    // reach scale multiplies the STRIDE only (D1's contract) - scaling the
    // acceptance bias would silently couple the hit band to Ray Length.
    float oneMeter = EFX_SSR_OneMeterNormalized();
    float bias = -s.startPos.z * oneMeter;
    // REFERENCE: steplength = (1 + noise*STEPNOISE) * position.z * 0.01 (metric),
    // drawn from the INDEPENDENT stride channel (the reference's IGNoise).
    float metricStep = (1.0 + noise.w * SSR_GLOSSY_STEP_NOISE) * EFX_SSR_NormalizedToMetricDepth(s.startPos.z) * SSR_GLOSSY_STEP_SCALE;
    float steplength = max(EFX_SSR_MetricToNormalizedDepth(metricStep) * s.rayLengthScale, 1.0e-8);
    // Quality-scaled stride growth (the glossy-blend lineage's own RayIncPreset
    // {2.0, 1.14, 1.045, 1.02}: the stride growth DECREASES at higher quality
    // tiers because the step count rises (17/65/161/321) and tighter growth
    // concentrates those samples near the origin where SSR detail matters most.
    // Resolved from the QUALITY TIER (setup.rayInc, frozen before any adaptive
    // budget reduction) - re-deriving it from a runtime-reduced step count let
    // the frame-time guard silently flip a 161-step Quality tier to the 65-step
    // tier's aggressive 1.14 growth.
    float rayInc = s.rayInc;
    float3 rayPos = s.startPos + rayDir * steplength;

    bool hit = false;
    float2 hitUV = s.uv;
    float traveled = 0.0;

    [loop] for (int i = 0; i < s.maxSteps; i++)
    {
        float2 traceUV = EFX_SSR_ViewSpaceToUV(rayPos, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
        if (EFX_SSR_IsOOB(traceUV)) break;
        float sceneZ = EFX_SSR_DepthToSpace(EFX_SampleDepth(traceUV), s.nearRatio, s.diffRatio);
        float check = sceneZ - rayPos.z;
        // REFERENCE: check < bias && check > -RAYDEPTH * max(steplength, 1).
        if (check < bias && check > -SSR_GLOSSY_RAY_DEPTH * max(steplength, oneMeter) * s.thicknessScale)
        {
            hit = true;
            hitUV = traceUV;
            traveled = length(rayPos - s.startPos);
            break;
        }
        rayPos += rayDir * steplength;
        steplength *= rayInc;
    }

    float3 spec = 0.0.xxx;
    float mask = 0.0;
    if (hit)
    {
        float3 hitColor = EFX_SSR_FetchHitColor(hitUV, s.uv, s.pristineSource);
        // REFERENCE: FinalColor.a = a * FadeFac with
        // FadeFac = 1 - pow(depth, InvTonemapper(depthfade)). The composite owns
        // the shared depth fade, so the trace reports the hit itself; keeping the
        // reference form here would apply the fade twice.
        mask = 1.0;
        spec = hitColor;
    }
    result.radiance = spec;
    result.confidence = mask;
    result.hitUV = hitUV;
    result.normalizedDistance = traveled;
    result.metricDistance = EFX_SSR_NormalizedToMetricDepth(traveled);
    result.edgeAttenuation = mask;
    result.hit = hit ? 1.0 : 0.0;
    result.miss = hit ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Implementation 5 - Hi-Z Conservative SSR.
// Reference: the conservative-DDA reference's traceSSR (the direct-depth
// conservative DDA - no pyramid, no AO dependency), REWRITTEN COMPLETE (D10)
// inside the reference's own pixel-scaled world (EFX_SSR_UVToPixelView /
// EFX_SSR_PixelViewToScreen: y-down, z in far-plane units, FOV-corrected so
// the space is exact metric view space). The previous port marched a direction
// imported from the canonical space with only its y flipped - dropping the
// Jacobian's ~1000x lateral scale - and kept z normalized, degenerating every
// z-calibrated constant; together those two defects collapsed every ray's
// projection toward the screen centre and admitted false hits through windows
// that always passed, which is why the reflections appeared in unnatural
// positions. The rewrite keeps ONE space end to end: positions, normals, the
// mirror direction, the DDA and the hit test all live in the pixel-view.
//
// The reference's per-pixel surface data (its RTF prepass) is reproduced as
// the technique's first pass: a frame-stable thickness-continuity walk plus a
// color-gradient roughness estimate, published through EFX_SSR_RTF (RG8). The
// march consumes it through getDRTF's exact window law
//   drtf.z = (0.01 + thickness) * depth * 320 * (0.25 + depth)
// (kept verbatim in the reference's own mixed units - normalized depth in,
// far-plane z units out, calibrated for the reference's FAR ~ 1000).
// ===========================================================================

// ---------------------------------------------------------------------------
// The RTF prepass (the reference's PS_RTFS: roughnessPass + thicknessPass).
// The reference walks a per-frame RANDOM direction and temporally smooths the
// result; the port's walk direction is FRAME-STABLE (a per-pixel hash), so the
// thickness field itself is temporally stable and no smoothing pass is needed
// - a documented improvement, not a loss. Runs as the technique's first pass
// and early-outs to zero for every other implementation (one uniform branch;
// the debug view keeps it alive at Strength 0 exactly as the estimator).
// ---------------------------------------------------------------------------
float4 EFX_SSR_RTFPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Framework-resolved debug routing (the shared pattern): the prepass stays
    // alive at Strength 0 while the effect's diagnostic view needs it.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSR_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_SSR_Debug, EFX_FWActive, (int)EFX_FW2.a);
    if (EFX_SSR_Implementation != 5) return float4(0.0, 0.0, 0.0, 0.0);
    if (EFX_SSR_Strength <= 0.0 && debugMode != 6) return float4(0.0, 0.0, 0.0, 0.0);
    float depth = EFX_SampleDepth(uv);
    // Sky carries no thickness information: treat it as a continuous surface
    // with zero roughness (the reference returns 1000 for its window).
    if (depth >= SSR_CONSERVATIVE_SKY_DEPTH)
        return float4(1.0, 0.0, 0.0, 0.0);
    // REFERENCE (thicknessPass): walk up to 4 pixels along a hashed direction,
    // both ways, counting how far the surface stays continuous (per-step depth
    // rise <= refDepth * 0.015); the result is normalized to [0,1].
    float phase = EFX_RT_JitterEx(pos.xy, false, EFX_SSR_JitterPattern);
    float2 orientVec = EFX_RT_SampleXi(phase, 3) - 0.5;
    float2 orientation = orientVec * rsqrt(max(dot(orientVec, orientVec), EFX_EPSILON));
    float2 thickness = 0.0;
    float previousXdepth = depth;
    float previousYdepth = depth;
    float depthLimit = depth * SSR_CONSERVATIVE_THICKNESS_CONTINUITY;
    bool validPos = true;
    bool validNeg = true;
    [loop] for (int d = 1; d <= SSR_CONSERVATIVE_THICKNESS_RADIUS; d++)
    {
        float2 stepUV = orientation * ReShade::PixelSize * float(d);
        if (validPos)
        {
            float2 c = uv + stepUV;
            float dd = (all(c >= 0.0) && all(c <= 1.0)) ? EFX_SampleDepth(c) : depth;
            if (dd - previousXdepth <= depthLimit) { thickness.x = float(d); previousXdepth = dd; }
            else validPos = false;
        }
        if (validNeg)
        {
            float2 c = uv - stepUV;
            float dd = (all(c >= 0.0) && all(c <= 1.0)) ? EFX_SampleDepth(c) : depth;
            if (dd - previousYdepth <= depthLimit) { thickness.y = float(d); previousYdepth = dd; }
            else validNeg = false;
        }
    }
    thickness /= float(SSR_CONSERVATIVE_THICKNESS_RADIUS);
    float thicknessOut = (thickness.x + thickness.y) * 0.5;
    // REFERENCE (roughnessPass, distilled): a color-gradient roughness - the
    // luma contrast over a 2-pixel cross, the quantity the reference's walk
    // measures - scaled so visibly textured surfaces land above the 0.1
    // promotion threshold and smooth surfaces below it.
    float2 px = ReShade::PixelSize * 2.0;
    float lC = EFX_Luma(EFX_SampleColor(uv).rgb);
    float lR = EFX_Luma(EFX_SampleColor(uv + float2(px.x, 0.0)).rgb);
    float lU = EFX_Luma(EFX_SampleColor(uv - float2(0.0, px.y)).rgb);
    float roughnessOut = saturate((abs(lR - lC) + abs(lU - lC)) * SSR_CONSERVATIVE_ROUGHNESS_CONTRAST);
    return float4(thicknessOut, roughnessOut, 0.0, 0.0);
}

// ---------------------------------------------------------------------------
// The reference's getDRTF at a trace position: the (roughness-inflated) depth,
// the RTF roughness, and the thickness window. The shared Thickness Scale
// multiplies the window (1.0 = the reference value).
// ---------------------------------------------------------------------------
void EFX_SSR_ConservativeDRTF(float2 uv, float thicknessScale, out float depth, out float roughness, out float window, out float rawDepth)
{
    depth = EFX_SampleDepth(uv);
    rawDepth = depth; // the pre-inflation linearized depth (the bounce-hit normal reuses it instead of re-fetching the texel)
    float2 rtf = tex2Dlod(EFX_SSR_RTFPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).xy;
    roughness = rtf.y;
    // REFERENCE: drtf.x += drtf.x * drtf.y * fNormalRoughness * 0.05.
    depth += depth * roughness * SSR_CONSERVATIVE_ROUGHNESS_INFLATE;
    // REFERENCE: drtf.z = (0.01 + thickness) * drtf.x * 320 * (0.25 + drtf.x).
    window = (SSR_CONSERVATIVE_THICKNESS_BASE + rtf.x) * depth
           * SSR_CONSERVATIVE_THICKNESS_SCALE
           * (SSR_CONSERVATIVE_THICKNESS_DEPTH_BIAS + depth) * thicknessScale;
}

// ---------------------------------------------------------------------------
// The reference's hit(): the thin-surface pre-gate, then the three windows -
// first-behind distance, behind-depth, and the x320 thickness window - all in
// the pixel-view's far-plane z units.
// ---------------------------------------------------------------------------
bool EFX_SSR_ConservativeHit(float3 currentWp, float3 screenWp, float depth, float window, float3 behindWp)
{
    // REFERENCE: if (fGIAvoidThin > 0 && drtf.z < drtf.x * 100 * fGIAvoidThin) return false;
    if (window < depth * 100.0 * SSR_CONSERVATIVE_AVOID_THIN) return false;
    if (currentWp.z >= screenWp.z)
    {
        if (currentWp.z <= behindWp.z + distance(screenWp, behindWp) * SSR_CONSERVATIVE_BEHIND_DISTANCE_SCALE) return true;
        if (currentWp.z <= screenWp.z + SSR_CONSERVATIVE_BEHIND_WINDOW_SCALE * abs(behindWp.z - screenWp.z)) return true;
        if (currentWp.z <= screenWp.z + window * saturate(depth * SSR_CONSERVATIVE_THICKNESS_DEPTH_WEIGHT)) return true;
    }
    return false;
}

EFX_SSR_TraceResult EFX_SSR_TraceHiZConservative(EFX_SSR_TraceSetup s, float2 noise)
{
    // Performance Opportunity: half-resolution SSR estimate with depth-aware
    // upsample and roughness-based early-out would be ~4x faster at Ultra
    // (currently 512 march steps/pixel at full resolution: the Conservative
    // DDA reference's 512-stride budget at the Ultra tier, each stride a
    // DDA cell-crossing plus a depth compare and a per-pixel DRTF fetch).
    // Half-res quarters the pixel count while the depth-aware upsample
    // preserves silhouette reflection edges; a roughness threshold early-out
    // would skip mirror-flat receivers whose contribution is zero anyway.
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    if (s.surfaceGate <= 0.0) return result; // Surface Target (folded into the region)

    // ---- The reference's own world, end to end ------------------------------
    float correction = EFX_SSR_PixelViewCorrection(s.tanV);
    float3 refWp = EFX_SSR_UVToPixelView(s.uv, s.centerDepth, correction);
    float3 N = EFX_SSR_PixelViewNormalD(s.uv, correction, s.centerDepth);
    // REFERENCE: lightVector = normalize(reflect(targetWp, targetNormal)) - the
    // camera->receiver POSITION vector mirrored about the pixel-view normal.
    // Building the direction HERE (not importing it from the canonical space)
    // is the core of the D10 rewrite: the two spaces share metric x/z but not
    // their y orientation or their lateral scale, and the previous port's bare
    // y-flip was the ~1000x error that collapsed every reflection toward the
    // screen centre.
    float3 rayVec = reflect(refWp, N);
    float rayLen2 = dot(rayVec, rayVec);
    if (rayLen2 < SSR_MIRROR_VALID_EPSILON) return result;
    float3 rayDir = rayVec * rsqrt(rayLen2);

    // The reference is a mirror tracer; Roughness adds the suite's bounded
    // lobe jitter (documented extension - the reference blurs rough
    // reflections through its merging coefficients, not its ray directions).
    // Compensated at the setup: the shipped default is the pure mirror.
    if (s.roughness > 0.0)
    {
        float3 jitterN = normalize(N + float3((noise * 2.0 - 1.0) * (s.roughness * s.scatterScale * SSR_CONSERVATIVE_JITTER_SCALE), 0.0));
        float3 jitterVec = reflect(refWp, jitterN);
        if (dot(jitterVec, N) > 0.0 && jitterVec.z > 0.0) rayDir = normalize(jitterVec);
    }

    // ---- First sample and the bounce ---------------------------------------
    // REFERENCE: incrementVector = normalize(dir) * 0.1; currentWp += increment.
    float3 incrementVector = rayDir * SSR_CONSERVATIVE_LIFT_STEP;
    float3 currentPos = refWp + incrementVector;
    float3 screen = EFX_SSR_PixelViewToScreen(currentPos, correction);
    float firstDepth, firstRough, firstWindow, firstDepthRaw;
    EFX_SSR_ConservativeDRTF(screen.xy, s.thicknessScale, firstDepth, firstRough, firstWindow, firstDepthRaw);
    float3 screenWp = EFX_SSR_UVToPixelView(screen.xy, firstDepth, correction);
    // REFERENCE: hit(currentWp, screenWp, drtf, 0) - all three windows with the
    // ORIGIN as the behind anchor (window 1 degenerates to 2*|screenWp|), and
    // the bounce is UNCONDITIONAL on a pass - no normal comparison. It exists
    // to separate the ray from the receiver's own coplanar shell or adjacent
    // geometry before the march starts.
    if (EFX_SSR_ConservativeHit(currentPos, screenWp, firstDepth, firstWindow, 0.0.xxx))
    {
        float3 hitN = EFX_SSR_PixelViewNormalD(screen.xy, correction, firstDepthRaw);
        rayDir = reflect(rayDir, hitN);
    }

    // ---- The march (the reference's traceSSR, RT Precision >= 2 DDA) --------
    float3 refVector = rayDir;
    incrementVector = refVector * SSR_CONSERVATIVE_LIFT_STEP;
    int stepBehind = 0;
    bool behind = false;
    float3 behindWp = 0.0.xxx;
    float3 beforeBehind = 0.0.xxx;
    float3 previousWp = refWp;
    // REFERENCE: maxDist = sqrt(W^2 + H^2) - the screen diagonal in the
    // pixel-view's own units; the shared Ray Length scales it (D1).
    float maxDist = sqrt((float)BUFFER_WIDTH * (float)BUFFER_WIDTH +
                         (float)BUFFER_HEIGHT * (float)BUFFER_HEIGHT) * s.rayLengthScale;
    int maxSteps = s.maxSteps;
    float dist = 0.0;
    int step = -1;
    bool hitFound = false;
    float2 hitUV = s.uv;
    float3 hitWp = 0.0.xxx;

    [loop] for (int guard = 0; guard < SSR_CONSERVATIVE_LOOP_GUARD; guard++)
    {
        if (step >= maxSteps * SSR_CONSERVATIVE_STEP_BUDGET_MULTIPLIER || dist >= maxDist) break;
        step++;
        if (step > maxSteps) incrementVector *= SSR_CONSERVATIVE_STEP_GROWTH;

        dist += length(incrementVector);
        currentPos += incrementVector;
        screen = EFX_SSR_PixelViewToScreen(currentPos, correction);
        // REFERENCE inScreen(float3): the uv bounds AND the z bounds (a point
        // behind the camera or beyond the far plane ends the march).
        if (screen.x < 0.0 || screen.x > 1.0 || screen.y < 0.0 || screen.y > 1.0 ||
            screen.z < 0.0 || screen.z > 1.0) break;

        float sceneDepth, sceneRough, sceneWindow, sceneDepthRaw;
        EFX_SSR_ConservativeDRTF(screen.xy, s.thicknessScale, sceneDepth, sceneRough, sceneWindow, sceneDepthRaw);
        float3 swp = EFX_SSR_UVToPixelView(screen.xy, sceneDepth, correction);
        behind = currentPos.z > swp.z;
        if (behind)
        {
            stepBehind++;
            // REFERENCE: the FIRST behind step captures the surface the ray
            // went behind and the ray's last in-front position.
            if (stepBehind == 1) { behindWp = swp; beforeBehind = previousWp; }
        }

        if (EFX_SSR_ConservativeHit(currentPos, swp, sceneDepth, sceneWindow, behindWp))
        {
            // REFERENCE: isHitBehind = stepBehind > 1 || (z >= swp.z + 50 &&
            // window >= 50); a behind hit reports the PRE-CROSSING position and
            // is REJECTED by the consumer - unless the surface is rough
            // (drtf.y >= 0.1), the reference's roughness promotion, which
            // accepts it back as a full hit (rough/cluttered surfaces reflect).
            bool isHitBehind = (stepBehind > 1) ||
                (currentPos.z >= swp.z + SSR_CONSERVATIVE_BEHIND_Z_WINDOW && sceneWindow >= SSR_CONSERVATIVE_BEHIND_Z_WINDOW);
            if (!isHitBehind)
            {
                hitFound = true;
                hitWp = currentPos;
            }
            else if (sceneRough >= SSR_CONSERVATIVE_ROUGHNESS_PROMOTION)
            {
                hitFound = true;
                hitWp = beforeBehind;
            }
            else break; // RT_HIT_BEHIND: the consumer rejects it; terminate.
            if (hitFound) hitUV = EFX_SSR_PixelViewToScreen(hitWp, correction).xy;
            break;
        }

        // REFERENCE snapping branch (the conservative DDA): the next 1-unit
        // cell boundary in x/y, then the stride is min(|dx|,|dy|) * (1 + depth*2.5).
        if (step <= maxSteps)
        {
            float2 nextWp = float2(refVector.x > 0.0 ? ceil(currentPos.x + 1.0) : floor(currentPos.x - 1.0),
                                   refVector.y > 0.0 ? ceil(currentPos.y + 1.0) : floor(currentPos.y - 1.0));
            float2 dWp = abs(nextWp - currentPos.xy);
            float minD = min(dWp.x, dWp.y);
            incrementVector = refVector * max(SSR_CONSERVATIVE_SNAP_FLOOR, minD * (1.0 + sceneDepth * SSR_CONSERVATIVE_SNAP_GROWTH));
        }

        if (!behind) stepBehind = 0;
        previousWp = currentPos;
    }

    // ---- The still-going-into-the-scene fallback ----------------------------
    // REFERENCE: `if (incrementVector.z > 0 && inScreen(...)) accept` -
    // UNCONDITIONAL on any crossing (the previous port's bisection gate was a
    // deviation that emptied the screen edges). A ray that leaves the screen
    // while still travelling into the scene reflects the exit region instead
    // of nothing, which is what makes the reference's edges read complete.
    if (!hitFound && incrementVector.z > 0.0)
    {
        float3 scr = EFX_SSR_PixelViewToScreen(currentPos, correction);
        if (scr.x >= 0.0 && scr.x <= 1.0 && scr.y >= 0.0 && scr.y <= 1.0 && scr.z >= 0.0 && scr.z <= 1.0)
        {
            hitFound = true;
            hitWp = currentPos;
            hitUV = scr.xy;
        }
    }

    // ---- The normal-disagreement gate ---------------------------------------
    // REFERENCE: distance(hitNormal, targetNormal) >= 0.2 - both normals from
    // the same pixel-view reconstruction. Rejects coplanar self-hits.
    if (hitFound)
    {
        float3 hitN = EFX_SSR_PixelViewNormal(hitUV, correction);
        if (distance(hitN, N) < SSR_CONSERVATIVE_NORMAL_DISAGREEMENT) hitFound = false;
    }

    // ---- The result ----------------------------------------------------------
    // REFERENCE: a hit carries alpha 1 - no edge fade, no distance fade; the
    // composite owns the reference's merging coefficients (brightness dimming,
    // roughness damping, orientation bias) and the distance fading.
    float3 spec = 0.0.xxx;
    float hitDistance = 0.0;
    if (hitFound)
    {
        spec = EFX_SSR_FetchHitColor(hitUV, s.uv, s.pristineSource);
        result.confidence = 1.0;
        hitDistance = length(hitWp - refWp);
    }
    result.radiance = spec;
    result.hitUV = hitUV;
    result.normalizedDistance = EFX_SSR_MetricToNormalizedDepth(hitDistance);
    result.metricDistance = hitDistance;
    result.edgeAttenuation = result.confidence;
    result.hit = hitFound ? 1.0 : 0.0;
    result.skyFallback = 0.0;
    result.miss = hitFound ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Shared sky fallback (the adaptive-thickness reference's PS_TraceRays EnableRayFallback), applied to
// every implementation through the shared result contract so the specialized
// feature is not limited to one core.
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_ApplySkyFallback(EFX_SSR_TraceSetup s, EFX_SSR_TraceResult result, float3 rayDir)
{
    if (EFX_SSR_SkyFallback == 0) return result;
    if (result.miss <= 0.0) return result;
    if (rayDir.y <= 0.0) return result;
    // REFERENCE: adaptiveDist = min(depth * 1.2 + 0.012, 10.0) in the reference's
    // normalized space; fallbackUV = saturate(ViewPosToUV(viewPos + dir * dist)).
    float adaptiveDist = min(s.centerDepth * SSR_ADAPTIVE_SKY_FALLBACK_DEPTH + SSR_ADAPTIVE_SKY_FALLBACK_BASE,
                             SSR_ADAPTIVE_SKY_FALLBACK_MAX);
    float3 fallbackPos = s.startPos + rayDir * adaptiveDist;
    float2 fallbackUV = EFX_SSR_ViewSpaceToUV(fallbackPos, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
    // REJECT rather than clamp. The reference saturates the projected coordinate,
    // which for a ray that leaves the frame samples the border texel - the same few
    // pixels repeated along the ray's iso-lines, i.e. stripes. An out-of-range
    // fallback is simply not taken.
    if (EFX_SSR_IsOOB(fallbackUV)) return result;
    // REFERENCE: mask = smoothstep(0, 0.2, 1 - uv.y) * saturate(rayDir.y * 5).
    // The reference applies its fresnelFade (max(0, dot(-viewDir, dir))^2) and
    // the orientation gate to the fallback exactly as to a hit (finalMask =
    // reflectionAlpha * fresnelFade * orientationIntensity); the orientation
    // gate is already folded into the published region, so only the grazing
    // term is added here.
    float fresnelFadeNV = max(0.0, dot(-s.viewDir, rayDir));
    float fresnelFade = fresnelFadeNV * fresnelFadeNV;
    float fallbackMask = smoothstep(0.0, SSR_ADAPTIVE_SKY_FALLBACK_TOP, 1.0 - s.uv.y)
                       * saturate(rayDir.y * SSR_ADAPTIVE_SKY_FALLBACK_UPWARD) * fresnelFade;
    if (fallbackMask <= 0.0) return result;
    // Sky Fallback mode 1 (Pristine Frame) forces the pristine capture: its
    // combo label and tooltip document the fetch in the framework-captured
    // pristine pre-effect frame, independent of the separate Reflection
    // Source control (whose Current Frame default would otherwise route the
    // fallback through the live frame - the tooltip-contract mismatch the
    // audit surfaced; modes 2's constant fill never touches this fetch).
    float3 fallbackColor = (EFX_SSR_SkyFallback == 2)
        ? EFX_SSR_EnvironmentColor
        : EFX_SSR_FetchHitColor(fallbackUV, s.uv, 1.0);
    result.radiance = fallbackColor;
    result.confidence = fallbackMask;
    result.hitUV = fallbackUV;
    result.edgeAttenuation = fallbackMask;
    result.skyFallback = 1.0;
    result.miss = 0.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Local depth-variation fallback. Framework metadata is authoritative when it is
// healthy, but a stale/zero variation verdict must not disable SSR when the
// bound depth texture demonstrably varies at the receiver. Constant or dummy
// depth stays rejected.
// ===========================================================================
float EFX_SSR_LocalDepthVariation(float2 uv, float centerDepth)
{
    float2 radius = ReShade::PixelSize * 8.0;
    float d0 = EFX_SampleDepth(uv + float2(radius.x, 0.0));
    float d1 = EFX_SampleDepth(uv - float2(radius.x, 0.0));
    float d2 = EFX_SampleDepth(uv + float2(0.0, radius.y));
    float d3 = EFX_SampleDepth(uv - float2(0.0, radius.y));
    float d4 = EFX_SampleDepth(uv + radius);
    float d5 = EFX_SampleDepth(uv - radius);
    float d6 = EFX_SampleDepth(uv + float2(radius.x, -radius.y));
    float d7 = EFX_SampleDepth(uv + float2(-radius.x, radius.y));
    float dMin = min(centerDepth, min(min(min(d0, d1), min(d2, d3)), min(min(d4, d5), min(d6, d7))));
    float dMax = max(centerDepth, max(max(max(d0, d1), max(d2, d3)), max(max(d4, d5), max(d6, d7))));
    return dMax - dMin;
}

// ===========================================================================
// Estimate pass: resolve the shared setup, dispatch, apply the optional
// motion-validated temporal resolve, publish radiance + region.
// ===========================================================================
void EFX_SSR_EstimatePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                        out float4 payloadOut : SV_Target0,
                        out float2 normalOut : SV_Target1)
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSR_FrameCount);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_SSR_OverrideDepth, EFX_SSR_DepthLayer, EFX_SSR_DepthNear, EFX_SSR_DepthFar, EFX_SSR_DepthCull, EFX_SSR_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int quality = EFX_Kernel_Quality(EFX_SSR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_Kernel_Debug(EFX_SSR_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Adaptive Sampling resolution (the shared override contract): texel 6.y
    // carries the framework's global Adaptive Sampling master switch. Without
    // the local override, a framework switch that is off resolves the policy
    // to Fixed Quality (0); without the framework the local selection applies.
    float4 EFX_FW6AS = EFX_Kernel_Texel(6);
    float4 EFX_FW9AS = 0.0.xxxx;
    // The minimum-budget channel (texel 9.y) is consumed only by
    // Frame-Time Guard and Hybrid Adaptive (policy 2/3). Fixed Quality
    // returns the requested count, and Depth/Edge Adaptive uses only its
    // already-available complexity signal. This uniform-coherent gate avoids
    // a per-pixel control-texture fetch whenever the shared floor is unused.
    if (!EFX_SSR_OverrideAS && EFX_FWActive && EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0)
    {
        EFX_FW9AS = EFX_Kernel_Texel(9);
    }
    const EFX_AdaptiveSamplingState adaptiveState = EFX_Kernel_AdaptiveSamplingState(EFX_SSR_OverrideAS, EFX_SSR_SamplingPolicy, EFX_SSR_TargetFrameTimeMs, EFX_SSR_MinimumBudgetRatio, 0.0, EFX_FWActive, EFX_FW6AS, EFX_FW9AS);
    const int samplingPolicyResolved = adaptiveState.policy;
    // Ray Tracing parameter resolution (the shared override contract). Unlike
    // the other Lighting effects, Reflections always ray-marches (every SSR
    // Ray Tracing group removed — the SSR march uses its own
    // Reflections-category controls (RayLength, FieldOfView, JitterPattern).
    // The framework's shared RT texels are not consumed here.

    float centerDepth = EFX_SampleDepth(uv);
    // Uniform-control-flow derivative: the Adaptive Thickness core consumes this
    // depth-edge mask, and ddx/ddy inside a dynamically non-uniform branch would
    // be undefined behaviour - so it resolves here, before any per-pixel branch,
    // for every pixel and rides to the trace through the setup.
    const float centerDepthEdgeMask = 1.0 - smoothstep(0.0, 0.002, fwidth(centerDepth));
    // Early-Bypass: present — Strength <= 0 (and not debug 6) folds into
    // ssrUniformActive = 0; the region factor becomes zero and the ssrActive
    // branch below never enters, so the receiver normal reconstruction, the
    // per-implementation trace (Stochastic / Adaptive Thickness / Linear /
    // Exponential / Glossy / Hi-Z Conservative), the hit color fetch
    // and the temporal history read are all skipped (bit-identical fast path
    // to the source through the composite's zero-region gate; debug 6 keeps
    // the estimator alive through the exemption). The strength-zero gate is
    // uniform-coherent (per draw).
    // Intensity 0 is as neutral as Strength 0 (the composite scales the traced
    // layer by both), so it folds into the same uniform-coherent bypass.
    const float ssrUniformActive = ((EFX_SSR_Strength > 0.0 && EFX_SSR_Intensity > 0.0) || debugMode == 6) ? 1.0 : 0.0;
    // PER-IMPLEMENTATION RECEIVER BOUNDARY (see the helper above): each
    // reference rejects receivers at its own sky depth, so the shared depth
    // gate, the baseline clamp and the history store all follow the selected
    // implementation's own domain. The near bound only excludes the depth
    // buffer's no-data sentinel (the references trace everything above it).
    const float receiverBoundary = EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation);
    const float geoPresence = (centerDepth > 1.0e-4 && centerDepth < receiverBoundary) ? 1.0 : 0.0;
    // Local depth-presence fallback for a missing legacy source or a stale
    // Framework variation verdict. A non-trivial receiver depth plus local
    // neighbourhood variation proves the depth buffer is bound and varying;
    // constant/dummy depth remains rejected even when the Framework is active.
    float localDepthVariation = 0.0;
    if (EFX_FWActive && !depthState.usable)
        localDepthVariation = EFX_SSR_LocalDepthVariation(uv, centerDepth);
    const bool localDepthProbe = (centerDepth > 0.0 && centerDepth < 1.0) &&
        (!EFX_FWActive || localDepthVariation > 5.0e-4);
    if (!depthState.usable && !localDepthProbe)
    {
        // Debug view 6 paints this path blue: a black diagnostic frame then means
        // "the march ran and missed", not "the effect never executed".
        payloadOut = float4(0.0, 0.0, (debugMode == 6) ? SSR_DEBUG_STATE_NO_DEPTH : 0.0, 0.0);
        normalOut = float2(2.0, 2.0); // the octahedral no-data sentinel
        return;
    }
    // Depth-gate state with the framework baseline clamped into the reflection
    // domain (see SSR_BASELINE_MAX_FRACTION). Everything else about the resolved
    // state is untouched, so the Depth Range presets behave exactly as documented.
    EFX_DepthState gateState = depthState;
    gateState.baseline = min(depthState.baseline, receiverBoundary * SSR_BASELINE_MAX_FRACTION);
    // Mutable: the Surface Target factor is folded in once the receiver normal
    // resolves (see below), so the published alpha stays the effect's region.
    float region = EFX_Kernel_DepthGateD(centerDepth, gateState, geoPresence * ssrUniformActive);
    const bool ssrActive = region > 0.0;

    float3 payload = 0.0.xxx;
    float rtHitConfidence = 0.0;
    float temporalSupport = 0.0;
    float2 ssrTraceNormalOct = float2(2.0, 2.0);
    bool ssrActiveNormalValid = false;

    if (ssrActive)
    {
        // FOV -> tangent pair, honouring the selected axis. tanH = tanV * aspect is
        // exact for a symmetric frustum, so the vertical form is used internally in
        // both cases: a horizontal FOV is converted once here rather than leaking a
        // second convention into the projection.
        float tanV, tanH;
        EFX_RT_TangentPair((float)EFX_SSR_FieldOfView, tanV, tanH);
        if (EFX_SSR_FieldOfViewAxis == 1)
        {
            float aspect = (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;
            tanH = tan(radians(clamp(EFX_SSR_FieldOfView, 30.0, 120.0)) * 0.5);
            tanV = tanH * rcp(aspect);
        }
        float nearRatio = EFX_SSR_MetricToNormalizedDepth(SSR_NEAR_PLANE);
        float diffRatio = 1.0 - nearRatio;

        float3 startPos = EFX_SSR_UVToViewSpace(uv, centerDepth, tanV, tanH, nearRatio, diffRatio);
        float3 viewDir = EFX_SafeNormalize(-startPos);
        float3 normal = EFX_SSR_ReconstructNormal(uv, centerDepth, tanV, tanH, nearRatio, diffRatio);
        if (EFX_SSR_Detail > 0.0) normal = EFX_SSR_CalculateBumpyNormal(uv, normal, EFX_SSR_Detail, EFX_FWActive);
        // Bent Normal Guidance (the shared Lighting-family bent-normal bus).
        if (EFX_SSR_BentNormalBias > 0.0 && EFX_SSR_Roughness > 0.0 && EFX_RT_AOBusFresh((float)EFX_SSR_FrameCount))
        {
            bool bentValid;
            float3 bent = EFX_RT_BentNormalSample(uv, bentValid);
            if (bentValid)
            {
                float bentScale = EFX_SSR_BentNormalBias * saturate(EFX_SSR_Roughness * 2.0);
                bentScale *= saturate(dot(bent, normal) * 4.0);
                normal = EFX_SafeNormalize(lerp(normal, bent, saturate(bentScale)));
            }
        }

        // Surface Target gate: resolved once, applied to every implementation.
        // A gated receiver traces nothing, publishes a closed region (so the
        // composite skips the spatial filter, whose taps would otherwise blend a
        // neighbour's reflection onto it) and leaves the history poisoned (D6).
        float targetGate = EFX_SSR_SurfaceTargetGate(normal);
        if (targetGate <= 0.0)
        {
            // Fully rejected receiver: no march, closed region, poisoned history.
            payloadOut = float4(0.0, 0.0, (debugMode == 6) ? SSR_DEBUG_STATE_GATED : 0.0, 0.0);
            normalOut = EFX_RT_OctEncode(normal);
            return;
        }
        // Geometry edge masking rides the same region factor as the Surface
        // Target gate: one multiply for the whole layer, shared by every
        // implementation, and skipped entirely while the control is 0.
        float geoMask = EFX_SSR_ResolveGeometryEdgeMask(uv, normal, tanV, tanH, nearRatio, diffRatio);
        // Fold the Surface Target factor into the published region: one multiply
        // for the whole layer, so every implementation gets the reference's
        // orientation gate at the reference's own cost (the composite fades the
        // layer, the conservation term and the history by it uniformly).
        region *= targetGate * geoMask;
        ssrTraceNormalOct = EFX_RT_OctEncode(normal);
        ssrActiveNormalValid = true;

        int maxSteps, binarySteps;
        EFX_SSR_ResolveQuality(quality, EFX_SSR_Implementation, maxSteps, binarySteps);
        // The Glossy core's stride growth is the QUALITY TIER's own (its
        // RayIncPreset), frozen here BEFORE the adaptive budget reduction -
        // deriving it from a runtime-reduced step count let the frame-time
        // guard silently flip a 161-step Quality tier to the 65-step tier's
        // aggressive growth.
        float tierRayInc = (quality == 0) ? 2.0 : ((quality == 1) ? 1.14 : ((quality == 2) ? 1.045 : 1.02));
        if (EFX_SSR_Implementation != 4) tierRayInc = 0.0; // only the Glossy core consumes it

        // Adaptive budget (the shared contract, applied to every implementation).
        float edgeComplexity = 1.0;
        if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
        {
            float2 px = ReShade::PixelSize;
            float dr = abs(EFX_SampleDepth(uv + float2(px.x, 0.0)) - centerDepth);
            float du = abs(EFX_SampleDepth(uv + float2(0.0, px.y)) - centerDepth);
            edgeComplexity = saturate(max(dr, du) * 32.0);
        }
        // The frame-time guard's budget resolution: while Override Adaptive
        // Sampling is off, the FRAMEWORK's own global target and floor (its
        // Adaptive Sampling group: texel 6.w and texel 9.y) drive the guard - the
        // local sliders are inert exactly as their tooltips document. With the
        // framework inactive the shipped local defaults keep rendering
        // identical.
        const float asTargetMs   = adaptiveState.targetFrameTimeMs;
        const float asMinRatio   = adaptiveState.minimumBudgetRatio;
        maxSteps = EFX_AdaptiveSampleCount(maxSteps, min(4, maxSteps), samplingPolicyResolved,
            edgeComplexity, EFX_SSR_FrameTimeMs, asTargetMs, asMinRatio);

        // Shared, temporally decorrelated phase. Every implementation consumes it.
        // FLICKER FIX. The phase advanced every frame unconditionally, which is only
        // correct when the history can be reprojected: without a published motion
        // vector the accumulation has nothing to align to, so a per-frame phase
        // change becomes visible temporal noise (the shimmer on Stochastic and
        // Conservative, and the grain everywhere). Every reference uses a
        // FRAME-STABLE phase - the exponential-stride reference's is `bayer(vpos, 3)`, the stochastic reference's is the
        // stratified vpos hash - and only the stochastic reference additionally accumulates. Doing
        // the same here: advance the phase per frame only while the provider is
        // publishing, otherwise hold it, so the residual noise becomes a fixed
        // dither the spatial filter can smooth instead of flicker.
        // SHIMMER FIX (found by the motion audit). The phase advanced on any valid
        // vector even when accumulation was switched off - so every pixel re-dithered
        // each frame with nothing to average it, which is the shimmer across all six
        // implementations. The phase may only advance when the history it feeds is
        // actually being accumulated; otherwise it holds, and the residual noise is a
        // fixed dither the spatial filter can smooth.
        // Single motion fetch shared by the jitter phase and the temporal resolve
        // below: the default form sampled the same texel twice on every path
        // where the phase fetch happened at all (same sampler, same coordinate).
        float4 ssrMotion = 0.0.xxxx;
        bool ssrMotionPublished = false;
        if (EFX_SSR_UseMotionHistory)
        {
            ssrMotionPublished = EFX_Motion_Published(EFX_SSR_FrameCount);
            if (ssrMotionPublished) ssrMotion = EFX_Motion_Sample(uv);
        }
        bool temporalPhase = ssrMotionPublished && EFX_Motion_IsValid(ssrMotion);
        float jitter = EFX_RT_JitterEx(pos.xy, temporalPhase, EFX_SSR_JitterPattern);
        float2 noise = EFX_RT_SampleXi(jitter, 0);
        // The Glossy core draws its hemisphere direction from THREE
        // decorrelated channels (the reference's float3 draw) and its stride
        // phase from a fourth, independent one (the reference feeds its march
        // IGNoise separately from its direction noise).
        float4 glossyNoise = float4(noise, EFX_RT_SampleXi(jitter, 1).x, EFX_RT_SampleXi(jitter, 2).x);

        EFX_SSR_TraceSetup setup;
        setup.uv = uv;
        setup.startPos = startPos;
        setup.viewDir = viewDir;
        setup.normal = normal;
        setup.centerDepth = centerDepth;
        setup.depthEdgeMask = centerDepthEdgeMask;
        setup.tanV = tanV;
        setup.tanH = tanH;
        setup.nearRatio = nearRatio;
        setup.diffRatio = diffRatio;
        setup.maxSteps = max(maxSteps, 1);
        setup.binarySteps = binarySteps;
        setup.rayInc = tierRayInc;
        setup.rayLengthScale = EFX_SSR_RayLengthScale();
        // PER-LINEAGE ROUGHNESS INTERPRETATION. The stochastic reference's own
        // default IS 0.1 (its ROUGHNESS), so it consumes the shared value
        // directly. The four mirror-only lineages (Adaptive Thickness, Linear
        // Trace, Exponential, Conservative DDA) trace pure mirrors at their own
        // defaults, so the shared 0.1 is compensated: the shipped state is the
        // exact mirror, and raising Roughness above the suite default scatters
        // those four exactly as the slider promises.
        float effectiveRoughness = saturate(EFX_SSR_Roughness + EFX_SSR_SurfaceRoughness * (1.0 - abs(normal.z)));
        if (EFX_SSR_Implementation == 1 || EFX_SSR_Implementation == 2 || EFX_SSR_Implementation == 3 || EFX_SSR_Implementation == 5)
            effectiveRoughness = saturate((effectiveRoughness - SSR_ROUGHNESS_SHARED_DEFAULT) / (1.0 - SSR_ROUGHNESS_SHARED_DEFAULT));
        setup.roughness = effectiveRoughness;
        setup.surfaceGate = targetGate;
        // Reference default: sample the current frame (the live back buffer), exactly
        // as all six references do. PristineFrame is opt-in for trace inspection.
        setup.pristineSource = (EFX_SSR_ReflectionSource == 1 && EFX_FWActive) ? 1.0 : 0.0;
        setup.accumulating = EFX_SSR_UseMotionHistory ? 1.0 : 0.0;
        setup.thicknessScale = clamp(EFX_SSR_ThicknessScale, 0.25, 4.0);
        // Without a history to average it, full-amplitude scatter is per-pixel dither.
        // The filter above widens with Roughness, so a reduced amplitude still reads
        // as a glossy blur while keeping the dither under what the filter can absorb.
        setup.scatterScale = (EFX_SSR_UseMotionHistory ? 1.0 : 0.35);
        setup.pixel = pos.xy;

        EFX_SSR_TraceResult traced = EFX_SSR_TraceResultEmpty();
        float3 traceRayDir = reflect(-viewDir, normal);
        if      (EFX_SSR_Implementation == 0) traced = EFX_SSR_TraceStochastic(setup, noise);
        else if (EFX_SSR_Implementation == 1) traced = EFX_SSR_TraceAdaptiveThickness(setup, noise);
        else if (EFX_SSR_Implementation == 2) traced = EFX_SSR_TraceLinear(setup, noise);
        else if (EFX_SSR_Implementation == 3) traced = EFX_SSR_TraceExponential(setup, noise);
        else if (EFX_SSR_Implementation == 4) traced = EFX_SSR_TraceGlossyBlend(setup, glossyNoise);
        else                                  traced = EFX_SSR_TraceHiZConservative(setup, noise);

        // Shared sky fallback (the adaptive-thickness reference's EnableRayFallback for every core).
        traced = EFX_SSR_ApplySkyFallback(setup, traced, traceRayDir);

        // Confidence cull: drop the weak long-range / near-silhouette hits that carry
        // most of the visible noise. 0 keeps every hit the reference keeps.
        if (traced.confidence < EFX_SSR_ConfidenceThreshold)
        {
            traced.confidence = 0.0;
            traced.hit = 0.0;
            traced.miss = 1.0;
            traced.radiance = 0.0.xxx;
        }
        // Tier 2 wiring: bent-normal specular occlusion (the shared
        // EFX_RT_SpecularOcclusion foundation, the Horvath bent-cone energy
        // law) on the traced hit radiance (opt-in, applied before the payload
        // assignment so the temporal history, the spatial filter and the
        // composite all consume the occluded radiance consistently; hit-gated
        // so the sky fallback and environment fill keep their documented
        // meaning). The bent normal comes from the shared Lighting-family bus
        // - the same source Bent Normal Guidance reads; a stale bus safely keeps
        // the unoccluded term. 0 (the default) is bit-identical.
        if (EFX_SSR_SpecularOcclusion > 0.0 && traced.hit > 0.0
            && EFX_RT_AOBusFresh((float)EFX_SSR_FrameCount))
        {
            bool soValid;
            float3 soBent = EFX_RT_BentNormalSample(uv, soValid);
            if (soValid)
            {
                float soTerm = EFX_RT_SpecularOcclusion(viewDir, soBent, EFX_SSR_Roughness);
                traced.radiance *= lerp(1.0, soTerm, saturate(EFX_SSR_SpecularOcclusion));
            }
        }
        payload = traced.radiance;
        rtHitConfidence = traced.confidence;

        // Environment fill for exhausted/missed rays. Applied only for an
        // explicit exhausted-ray miss - never for a depth bypass or a rejected
        // receiver - so a black environment stays neutral without hiding whether
        // the trace executed.
        if (traced.miss > 0.0 && traced.skyFallback <= 0.0 && any(EFX_SSR_EnvironmentColor > 0.0))
        {
            payload = EFX_SSR_EnvironmentColor;
            // An explicit environment fill is a deliberate replacement, so it gets
            // full coverage; otherwise a miss would contribute nothing.
            traced.confidence = 1.0;
        }
        // The published alpha becomes the COMPOSITE COVERAGE - depth region x trace
        // mask - not the depth region alone. The composite then blends the layer in
        // proportion to coverage, which is what every reference does; the previous
        // form had no mask available at composite time and approximated it with the
        // layer's own magnitude, which lifted every dim-reflection area and added
        // coloured luminance on top of the source (+38% on a 0.3 grey with a mid
        // hit colour, measured).
        region *= saturate(traced.confidence);

        // Temporal resolve through the shared motion-vector-validated history.
        // The current-frame result is authoritative: history can only improve it,
        // and every rejection path leaves it untouched.
        // Neutral bypass: the shared chain's feedback is the (bounded) History
        // Weight scaled by only-decreasing modulations, so at History Weight 0
        // with Oklab temporal off the blend is the identity and the whole block
        // is dead work (the documented "0 keeps only the current frame"). The
        // Oklab path is exempt from the bypass: its encode/decode round trip is
        // not bit-exact, so it must keep running even at zero feedback.
        float3 currentFramePayload = payload;
        if ((EFX_SSR_HistoryWeight > 0.0 || EFX_SSR_OklabTemporal > 0.0)
            && ssrMotionPublished)
        {
            float4 motion = ssrMotion;
            float confidenceThreshold = EFX_SSR_OverrideMotion ? EFX_SSR_MotionConfidence : -1.0;
            // The provider's vectors are ESTIMATED on a discrete lattice (the
            // Nine-Point Match publishes one of nine integer offsets inside its
            // search radius, so nothing exists between 0 and 6 px). That error is a
            // BIAS, not noise: it does not average away with a longer history, it
            // smears by (memory x bias) - at 0.85 the memory is 5.7 frames, so a
            // 1-2 px bias trails 6-11 px. The weight is therefore bounded here at
            // 0.5 when the estimated flow drives the resolve, halving that trail;
            // the control still tunes within the bound.
            // Motion-vector magnitude in pixels (motion.rg are normalized UV
            // displacement, Motion.fxh lines 31-35). The 16-px reference is
            // this effect's own short-range fade scale (the shared temporal
            // helper's motion-decay normalization is the wider 256-px form).
            float motionPixels = length(motion.rg * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
            float motionFade = 1.0 - saturate(motionPixels / 16.0) * EFX_SSR_MotionFade;
            // At-rest restoration (the History Weight tooltip's documented
            // "applies in full where the reprojection holds at rest"): a pixel
            // with sub-lattice motion (the provider's Nine-Point Match
            // publishes integer-pixel offsets, so anything below 1 px is
            // effectively zero flow with no bias to trail) lifts the 0.5
            // estimated-flow bound back toward the control's full range - the
            // former unconditional min(HistoryWeight, 0.5) made the upper
            // half of the slider's documented 0..0.95 range dead on every
            // pixel, moving or still.
            float hwCeil = lerp(0.95, 0.5, saturate(motionPixels));
            // Distant receivers carry larger reprojection error per unit camera
            // motion, so the history ceiling scales DOWN with depth (near
            // receivers keep the full bound, far receivers are halved). The
            // previous form was inverted - lerp(0.5, 1.0, depth) gave FAR
            // receivers the maximum history and over-accumulated exactly the
            // reflections with the largest reprojection error.
            float depthAtt = lerp(1.0, 0.5, saturate(centerDepth / EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation)));
            float historyWeight = min(EFX_SSR_HistoryWeight, hwCeil) * motionFade * depthAtt;
            float4 history = EFX_RT_TemporalHistory(uv, centerDepth, EFX_RT_ReflectionHistoryPoint,
                motion, (float)EFX_SSR_FrameCount, confidenceThreshold,
                false, false, currentFramePayload, historyWeight,
                EFX_SSR_AdaptiveFeedback, EFX_SSR_MotionDecay, EFX_SSR_CatmullRomHistory);
            temporalSupport = history.a;
            payload = lerp(payload, history.rgb, history.a);
            if (EFX_SSR_OklabTemporal > 0.0)
                payload = lerp(payload, EFX_OklabLerp(currentFramePayload, history.rgb, history.a), EFX_SSR_OklabTemporal);
        }
        // NO UN-COMPENSATED ACCUMULATION. An earlier build blended a same-UV history
        // when no motion vector was published, to fight noise. That is exactly the
        // motion smearing / warping under camera movement: with no reprojection the
        // history is misaligned by the camera delta and drags the previous frame's
        // reflection across the new one. The references that accumulate all
        // reproject (the stochastic and adaptive-thickness references with their own flow estimator, the glossy-blend reference
        // with motion vectors); the ones that do not - the exponential-stride and linear-trace references - show a
        // single frame and lean on a spatial filter instead. This does the same: a
        // frame with no published vector shows the current-frame trace alone, and
        // the frame-stable phase below means that trace is a fixed dither rather
        // than shimmer.
    }

    // Diagnostic handoff (view 6): radiance magnitude + hit confidence + support.
    // Debug view 6 channel contract:
    //   red   = reflection luminance x4
    //   green = hit confidence (0 on a miss, the per-implementation fade or the
    //           sky-fallback mask on a hit)
    //   blue  = state code: 0 = traced, SSR_DEBUG_STATE_OUT_OF_RANGE = the Depth
    //           Range preset excluded this pixel, SSR_DEBUG_STATE_GATED = Surface
    //           Target / geometry edge mask rejected it, SSR_DEBUG_STATE_NO_DEPTH =
    //           no usable depth buffer. A black frame is therefore unambiguous.
    float stateCode = ssrActive ? 0.0 : SSR_DEBUG_STATE_OUT_OF_RANGE;
    float3 diagnostic = (debugMode == 6)
        ? float3(saturate(EFX_Luma(payload) * 4.0), rtHitConfidence, stateCode)
        : payload;
    payloadOut = float4(diagnostic, region);
    normalOut = ssrActiveNormalValid ? ssrTraceNormalOct : float2(2.0, 2.0);
}

// ===========================================================================
// Radius-actuated spatial filter. The shared EFX_RT_SpatialFilter takes a blend
// STRENGTH over a fixed 3x3 kernel, so routing the Filter Radius control into its
// strength parameter made the slider look inert: it moved the mix from 5% to 10%
// and never widened the kernel. This form scales the tap SPACING by the radius -
// what the control promises, and what the exponential-stride reference's
// SSR_FILTER_SIZE does - which also makes Roughness visible on every
// implementation, including the ones whose reference expresses roughness through
// its filter rather than through ray jitter.
//
// COVERAGE-WEIGHTED TAPS (D11, the reference family's principle: coverage lives in the
// WEIGHT, never in the COLOR). A miss tap publishes radiance 0 with coverage 0;
// the previous depth+color bilateral gave such taps their full depth weight, so
// they dragged the neighborhood average toward black exactly where hits are
// sparse - the hit/miss boundaries on far upper surfaces - which compounded the
// dark-patch regression. Every tap is now weighted by its own published
// coverage (alpha), so a miss contributes nothing to either sum, exactly like
// the reference family's premultiplied blur.
// ===========================================================================
float3 EFX_SSR_SpatialFilter(float2 uv, float3 estimate, sampler2D estimatePoint,
                             float centerDepth, float radiusPixels, float strength, float normalStop)
{
    if (strength <= 0.0) return estimate;
    float2 px = ReShade::PixelSize * radiusPixels;
    float3 centerN = 0.0.xxx;
    bool centerValid = false;
    if (normalStop > 0.0)
    {
        float2 oct = tex2Dlod(EFX_SSR_HitNormalsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).xy;
        centerValid = all(abs(oct) <= 1.5); // 1.5 rejects the (2,2) no-data sentinel
        centerN = EFX_RT_OctDecode(oct);
    }
    // A rotated eight-point ring rather than a 3x3 lattice. A square grid at a
    // non-integer spacing leaves the grid itself in the output - the tiny
    // cross-hatch of dots on the reflection - because the taps are sparse and their
    // positions are axis-aligned. Eight taps on a ring at 22.5 degrees sample the
    // disc without an axis-aligned residue, for the same eight fetches.
    // SOTA depth-adaptive bilateral threshold: the hardcoded 0.01 was a fixed
    // compromise that over-blurred near-depth edges (where 0.01 is a large
    // fraction of the receiver depth) and under-accepted far-depth neighbors
    // (where the depth buffer's precision is finer and the same world-distance
    // produces a smaller depth step). The depth-relative form
    // max(centerDepth * 0.02, 0.005) keeps the default 0.01 behavior at the
    // mid-range (centerDepth = 0.5), tightens near edges (preserves contact
    // sharpness where it is most visible) and widens far (accepts the
    // precision-matched neighbors distant reflections need). Bit-identical at
    // the mid-range default, better-conditioned at the extremes.
    float bilateralDepthThreshold = max(centerDepth * 0.02, 0.005);
    float3 accum = estimate;
    float weightSum = 1.0;
    [unroll] for (int tap = 0; tap < 8; ++tap)
    {
        // cos/sin of tap*45deg + 22.5deg, precomputed by the compiler from the
        // unrolled constant index.
        float angle = (float(tap) + 0.5) * 0.7853981634;
        float2 dir;
        sincos(angle, dir.y, dir.x);
        float2 sampleUV = EFX_ClampUV(uv + dir * px);
        float depthWeight = exp2(-abs(EFX_SampleDepth(sampleUV) - centerDepth) / bilateralDepthThreshold);
        float4 sampleData = tex2Dlod(estimatePoint, float4(sampleUV, 0.0, 0.0));
        // The tap's own coverage (the published region alpha) scales its weight:
        // a miss contributes nothing to either sum instead of averaging in black.
        float tapCoverage = saturate(sampleData.a);
        float3 delta = abs(sampleData.rgb - estimate);
        float weight = depthWeight * tapCoverage / (1.0 + max(max(delta.x, delta.y), delta.z));
        if (normalStop > 0.0 && centerValid)
        {
            float2 tapOct = tex2Dlod(EFX_SSR_HitNormalsPoint, float4(sampleUV, 0.0, 0.0)).xy;
            if (all(abs(tapOct) <= 1.5))
                weight *= lerp(1.0, saturate(dot(centerN, EFX_RT_OctDecode(tapOct))), normalStop);
        }
        accum += sampleData.rgb * weight;
        weightSum += weight;
    }
    return lerp(estimate, accum / max(weightSum, EFX_EPSILON), saturate(strength));
}

// ===========================================================================
// Composite pass: Fresnel (per-implementation F0) + Intensity + conservation
// blend, routed through EFX_CompositeMasked with Strength as the opacity.
// ===========================================================================
float4 EFX_SSR_CompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSR_FrameCount);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_SSR_OverrideDepth, EFX_SSR_DepthLayer, EFX_SSR_DepthNear, EFX_SSR_DepthFar, EFX_SSR_DepthCull, EFX_SSR_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_SSR_OverrideBlend, EFX_SSR_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_SSR_OverrideBlend, EFX_SSR_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int debugModeRaw = EFX_Kernel_Debug(EFX_SSR_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Lazy grain texels: provably dead in BOTH override states - with
    // Override Film Grain ON, EFX_Kernel_GrainState resolves every field
    // from the local sliders; with the override OFF, EFX_Kernel_FilmGrainDelta
    // returns the zero delta before reading the state (and the state is this
    // effect's only consumer of the texels). Passing zeros unconditionally is
    // bit-identical and saves two control-texture fetches per pixel in the
    // override-off (default) configuration (the former unconditional fetch
    // form paid them in every configuration).
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    float4 EFX_FW4 = EFX_Kernel_Texel(4);
    float4 EFX_FW5 = EFX_Kernel_Texel(5);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_SSR_OverrideGrain, EFX_SSR_Grain, EFX_SSR_GrainAmount, EFX_SSR_GrainSize,
                                                            EFX_SSR_GrainAnchor, EFX_SSR_GrainShadowReach, EFX_SSR_GrainHighlightReach,
                                                            EFX_SSR_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_SSR_OverrideDD, EFX_SSR_DebandMode, EFX_SSR_DebandStrength, EFX_SSR_DebandThreshold, EFX_SSR_DebandSampling, EFX_SSR_DitherMode, EFX_SSR_DitherStrength, EFX_SSR_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Screenshot guard (the suite contract Virtual Lights implements locally):
    // while ReShade captures a screenshot, every diagnostic view (2 and above)
    // collapses to Normal for this frame, so no diagnostic can leak into a
    // screenshot through this pass's own early returns (view 6 below) - the
    // shared EFX_DebugOutput guard at the composite cannot see those returns.
    // The fetch runs only while a diagnostic view is selected (the composite
    // path pays nothing); with the framework inactive the guard is inert.
    int debugMode = (debugModeRaw >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5) ? 0 : debugModeRaw;
    // Chromatic Aberration override contract: the per-effect toggle
    // routes to this effect's own uniforms; otherwise the framework globals
    // published in texel 1.z/.w (mode and strength) and texel 9.x (spread)
    // apply. When the override is OFF no local fringe is computed here - the
    // framework's own full-screen CA pass covers the frame. When ON, the LOCAL
    // fringe applies exactly where the reflections are active (the composite
    // gates it by the shared composite-weight region factor).
    const int caMode = EFX_Kernel_PickI(EFX_SSR_OverrideCA, EFX_SSR_CA, EFX_FWActive, (int)EFX_FW1.z, EFX_KERNEL_CA_MODE);
    const float caStrength = EFX_Kernel_PickF(EFX_SSR_OverrideCA, EFX_SSR_CAStrength, EFX_FWActive, EFX_FW1.w, EFX_KERNEL_CA_STRENGTH);
    const float4 EFX_FW9CA = (caMode > 0 && EFX_FWActive) ? EFX_Kernel_Texel(9) : float4(1.0, 0.0, 0.0, 0.0);
    const float caSpread = EFX_SSR_OverrideCA ? max(EFX_SSR_CASpread, 0.0) : EFX_FW9CA.x;

    float4 stored = tex2Dlod(EFX_SSR_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    if (debugMode == 6) return float4(stored.rgb, 1.0);

    float3 payload = stored.rgb;
    // stored.a is the composite coverage (depth region x trace mask); the depth
    // region alone is what gates the filter and the shaping below, so both use it.
    float region = stored.a;
    float3 rawColor = src.rgb;
    float compositeWeight = 0.0;
    if (region > 0.0)
    {
        float depth = EFX_SampleDepth(uv);
        // Roughness-driven spatial filter, now active for every implementation
        // (the previous build excluded the Linear core, which left its noise
        // unfiltered in the one place the reference also filters).
        // Filter Radius is gated on ITS OWN value, not on Roughness. The previous
        // form required Roughness > 0, so with Roughness at 0 - the setting that
        // reads as "clearest" - the control was dead, which is why it looked
        // non-functional in every implementation. Radius sets the tap spacing and
        // Roughness now only shapes the blend, so each control is independently
        // audible. Filter Radius 0 remains the reference's own early-out
        // (SSR_FILTER_SIZE == 0 returns the centre sample untouched).
        // ROUGHNESS OWNS THE BLUR. Roughness scatters each pixel's ray, and with
        // accumulation off that scatter is a fixed per-pixel dither - the tiny
        // cross-hatch of dots that appears as Roughness rises. Every reference that
        // uses scatter smooths it (the stochastic reference's 9x9 normal prepass plus a 0.98 history,
        // the glossy-blend reference's three spatial passes, the exponential-stride reference's separable blur); the equivalent here
        // is that the filter widens with Roughness automatically, so a rougher
        // reflection reads as a smooth glossy blur rather than as noise. Filter Radius
        // stays as an additional user scale on top, and 0 at zero roughness keeps the
        // sharp mirror free of any filtering at all.
        // Distant receivers correlate with distant hits, and distant hits
        // jump more pixels per camera delta. Widen the kernel with receiver
        // depth so distant reflections get spatially stabilized without
        // forcing the user to raise Roughness or FilterRadius globally.
        float depthWiden = 1.0 + 3.0 * saturate((depth - EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation) * 0.5) / (EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation) * 0.5));
        float kernelPixels = clamp((2.5 * EFX_SSR_Roughness + 2.0 * EFX_SSR_FilterRadius) * depthWiden, 0.0, 8.0);
        if (kernelPixels > 0.4)
        {
            float filterBlend = saturate(0.25 + 0.75 * saturate(EFX_SSR_Roughness * 2.0));
            payload = EFX_SSR_SpatialFilter(uv, payload, EFX_SSR_TemporalPoint, depth,
                                            kernelPixels, filterBlend, EFX_SSR_NormalAwareFilter);
        }
        if (dot(payload, payload) > 0.0)
        {
            float depthFade = EFX_SSR_CompositeDepthFade(EFX_SSR_Implementation, depth);

            // Unified Base Reflectivity: the six implementations share
            // ONE always-active F0 (the former per-implementation reference table
            // and its 'Override Base Reflectivity' toggle are removed). Each
            // reference's shipped reflectivity is restored by setting the slider
            // accordingly (the table lives in the F0 tooltip): Stochastic 1.0,
            // Adaptive Thickness 0.5, Exponential 0.04, Glossy Blend 0.05, and the
            // Linear Trace / Conservative DDA ports - which previously carried no
            // Fresnel term on top of their cores' own falloff - now receive the
            // shared Schlick term as well.
            float f0 = saturate(EFX_SSR_F0);
            float tanV, tanH;
            EFX_RT_TangentPair((float)EFX_SSR_FieldOfView, tanV, tanH);
            if (EFX_SSR_FieldOfViewAxis == 1)
            {
                float aspect = (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;
                tanH = tan(radians(clamp(EFX_SSR_FieldOfView, 30.0, 120.0)) * 0.5);
                tanV = tanH * rcp(aspect);
            }
            float nearRatio = EFX_SSR_MetricToNormalizedDepth(SSR_NEAR_PLANE);
            float diffRatio = 1.0 - nearRatio;
            float3 surfacePos = EFX_SSR_UVToViewSpace(uv, depth, tanV, tanH, nearRatio, diffRatio);
            float3 viewDir = EFX_SafeNormalize(-surfacePos);
            float3 normal = EFX_SSR_ReconstructNormal(uv, depth, tanV, tanH, nearRatio, diffRatio);
            float NdotV = saturate(dot(normal, viewDir));
            // Fresnel: one shared Schlick term for every implementation.
            //   fresnel = f0 + (1 - f0) * pow(1 - NdotV, exponent)
            // The Glossy Blend port keeps its lineage's roughness-lerped exponent,
            // so rough glossy surfaces keep full-strength Fresnel; every other
            // implementation uses the Reflection Exponent slider directly. The
            // former coreOwnsFalloff bypass for Linear Trace / Conservative DDA is
            // removed together with the override: those cores' own falloff composes
            // with the shared Schlick term now (lower F0 if the composite reads too
            // reflective on those ports).
            float fresnelExponent = max(EFX_SSR_FresnelExponent, 1.0);
            if (EFX_SSR_Implementation == 4)
                fresnelExponent = lerp(SSR_GLOSSY_FRESNEL_EXPONENT, 0.0, saturate(EFX_SSR_Roughness));
            // NaN guard: at Roughness 1.0 the glossy exponent resolves to
            // exactly 0, and a camera-facing pixel reconstructs NdotV == 1.0 -
            // the base hits exactly 0, so pow(0, 0) = exp2(0 * log2(0)) fed
            // -inf * 0 = NaN into the composite weight. The 1e-6 base floor
            // keeps the exponent-0 form at exactly F0 (= 1.0 - f0 * 0 when the
            // base is floored... precisely: pow(eps, 0) = 1, so fresnel = 1)
            // while every other configuration is bit-identical (the floor
            // only binds where the base was exactly 0, whose former result
            // was NaN).
            float fresnel = f0 + (1.0 - f0) * pow(max(1.0 - NdotV, 1.0e-6), fresnelExponent);

            // The layer is the reflection itself (unmasked radiance x Intensity x
            // the implementation's own depth fade); `fresnel` moves into the blend
            // weight below.
            float3 spec = payload * EFX_SSR_Intensity * depthFade;
            // The conservative-DDA reference's merging coefficients: intensity x
            // (1 - brightness) x roughness damping x the orientation bias. Bright
            // surfaces reflect less (the white-on-white blowout guard), rough
            // surfaces reflect less, and up-screen/toward-camera receivers get the
            // preferred orientation's bias - the reference's own three dials at
            // their shipped values (0.5, 0.5).
            if (EFX_SSR_Implementation == 5)
            {
                float baseLuma = EFX_Luma(src.rgb);
                float2 rtf = tex2Dlod(EFX_SSR_RTFPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).xy;
                float rCoef = lerp(1.0, saturate(1.0 - rtf.y * 10.0), SSR_CONSERVATIVE_MERGING_ROUGHNESS);
                float oCoefRaw = saturate(dot(normal, SSR_CONSERVATIVE_PREFERRED_ORIENTATION));
                float o = SSR_CONSERVATIVE_MERGING_ORIENTATION;
                float oCoef = (1.0 - o) + lerp(1.0, oCoefRaw, o) * o;
                spec *= (1.0 - saturate(baseLuma)) * rCoef * oCoef;
            }
            // The reflected sample is a frame colour, so the layer belongs in the
            // display range: compress only the headroom above white (values at or
            // below 1 untouched) so Intensity still lifts a dim reflection without
            // turning a bright one into a bloom.
            float3 overWhite = max(spec - 1.0, 0.0);
            spec = min(spec, 1.0) + overWhite / (1.0 + overWhite);

            // Composite model - the CONSERVATION IDENTITY, completed (D12).
            // Every reference in the family expresses its blend additively with a
            // weight drawn from the reflection's own magnitude:
            //   lerp(src, spec / c, c)  ==  src * (1 - c) + spec,   c = saturate(|spec|)
            // which is energy conserving for HDR radiance and needs no extra
            // payload channel. The previous build computed the weight from the
            // region and Fresnel ALONE (c = region * fresnel), which turned the
            // lerp into a full replacement: on the stochastic core (F0 = 1, so
            // fresnel = 1) a dark hit color REPLACED a bright receiver at weight ~1
            // - the amplifier behind the dark shadowy patches on upper surfaces.
            // The identity's c factor is restored below: the weight carries the
            // layer's own magnitude, so a dark reflection can only ever tint, and
            // a miss (spec = 0, c = 0) leaves the source bit-identical.
            float specPeak = max(spec.r, max(spec.g, spec.b));
            float conservation = saturate(specPeak);
            compositeWeight = saturate(region * fresnel) * conservation;
            rawColor = (conservation > 1.0e-4) ? spec * rcp(conservation) : spec;
        }
    }
    float4 raw = float4(rawColor, src.a);

    // Override presence-scaling (): compositeWeight is
    // already the reflection presence, so it passes as the composite's REGION
    // argument below and the local Override systems scope to it exactly once.
    // (The former OverrideBlend fold of compositeWeight into the opacity was
    // removed - the squared-presence defect: the composite gates the blend by
    // the same compositeWeight region, so the fold dimmed every
    // partial-coverage reflection twice wherever the override was on. The
    // identical defect AO's composite documents and removed; OverrideDepth is
    // likewise not applied to the region - it would double-gate.)
    float effectiveOpacity = saturate(opacity * EFX_SSR_Strength);
    // Grain presence: applied exactly once. compositeWeight is BOTH the
    // grain presence and the composite region here, so the former form
    // (passing compositeWeight as the delta's presence scale as well) faded
    // the grain quadratically at partial coverage; the ternary keeps the
    // lazy skip (no synthesis where nothing reflects) while the region term
    // carries the presence exactly once.
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_SSR_OverrideGrain, grainState, pos.xy, raw.rgb,
                                                   compositeWeight > 0.0 ? 1.0 : 0.0, EFX_SSR_Timer * 0.001, debugMode);
    // LOCAL chromatic-aberration fringe: computed only while Override
    // Chromatic Aberration is enabled (the framework's full-screen CA pass covers
    // the frame while OFF). The shared composite gates the fringe by the composite
    // weight, so the LOCAL CA applies exactly where the reflections are active.
    // Skipped for the effect-specific diagnostic 6 (its content never reaches the
    // composite).
    float3 caFringe = 0.0.xxx;
    if (EFX_SSR_OverrideCA && caMode > 0 && caStrength > 0.0 && debugMode != 6)
        caFringe = EFX_CA_Fringe(src.rgb, uv, caMode, caStrength, EFX_KERNEL_CA_LENS, caSpread, 0.0);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, compositeWeight, grainDelta + caFringe);

    if (debugMode != 6)
    {
        if (EFX_SSR_OverrideDD)
        {
            // The shared stage is restricted to the areas or regions
            // where the reflections are active - outside the composite region it
            // passes through untouched (replacing the former strength-scaling
            // form, whose proportional fade leaked a residual dither/deband floor
            // into inactive pixels).
            float4 ddProcessed = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 7);
            finalColor = float4(lerp(finalColor.rgb, ddProcessed.rgb, saturate(compositeWeight)), finalColor.a);
        }
        else if (debugMode >= 7 && debugMode <= 9)
        {
            // Override OFF + shared Debanding & Dithering diagnostic
            // view: render the on-demand preview of the resolved (global)
            // systems. The global application itself lives in the framework's
            // full-screen DebandDither pass, which covers the entire frame
            // exactly once before any EchelonFX effect runs - the composite
            // passes through untouched here, so the shared settings are never
            // applied a second time.
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 7);
        }
        // Override OFF, normal output: inherits the framework's full-screen
        // debanding & dithering application (no per-effect re-application).
    }
    return EFX_DebugOutput(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound, depthState.cull, depthState.usable);
}

// ===========================================================================
// Store pass: publish the resolved payload into the frame-tagged history.
// ===========================================================================
float4 EFX_SSR_StorePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1); // contractually mandated uniform trio
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSR_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_SSR_Debug, EFX_FWActive, (int)EFX_FW2.a);

    float depth = EFX_SampleDepth(uv);
    if (depth >= EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation))
        return float4(0.0, 0.0, 0.0, -(EFX_FrameTag(EFX_SSR_FrameCount) + 1.0));

    float4 stored = tex2Dlod(EFX_SSR_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    // Same-depth ghost clamp (the shared EFX_RT_TemporalStoreClamp). The 0.0001
    // floor marks valid history data so a fully-dark reflection keeps a nonzero
    // seed: the composite multiplies history by Fresnel x depth fade x intensity,
    // so a zero seed would stay permanently dark.
    // The neighborhood clamp shapes payload that a LATER frame can consume
    // through the temporal blend; with Temporal Accumulation off (or a zero
    // History Weight) the blend weight is exactly 0 and the nine-tap clamp is
    // dead work on every pixel (the stored payload feeds only that blend).
    // Bypassed pixels (sky, out of range, Strength 0, Surface-Target gated)
    // and diagnostic frames join the guard: their stored payload is discarded
    // and the tag poisoned below, so the clamp is equally unobservable there
    // (AO's store pass guards the same way).
    float3 storedPayload = (EFX_SSR_UseMotionHistory && EFX_SSR_HistoryWeight > 0.0
                            && stored.a > 0.0 && debugMode != 6)
        ? max(EFX_RT_TemporalStoreClamp(stored.rgb, uv, EFX_SSR_TemporalPoint, EFX_SSR_HistoryClamp), 0.0001)
        : max(stored.rgb, 0.0001);
    float tag = EFX_FrameTag(EFX_SSR_FrameCount);
    // Diagnostic frames and bypassed pixels (sky, out of range, Strength 0,
    // Surface-Target gated) poison the tag AND publish a zero payload, so no
    // diagnostic or stale value can leak into the GI bounce reader.
    return float4((debugMode == 6 || stored.a <= 0.0) ? 0.0.xxx : storedPayload,
                  (debugMode == 6 || stored.a <= 0.0) ? -(tag + 1.0) : tag);
}

technique EchelonFX_Reflections <
    enabled = false;
    ui_label = "EchelonFX | Reflections";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*               EchelonFX | Reflections                *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Six screen-space reflection implementations behind\n"
        "one shared settings contract; each has its own march\n"
        "methodology (stride, hit band, falloff).\n"
        "\n"
        "Stochastic SSR: jittered mirror march with\n"
        "  bisection refinement and dynamic thickness\n"
        "Adaptive Thickness SSR: K-space march with\n"
        "  grazing-compensated adaptive thickness\n"
        "Linear Trace SSR: constant stride, first hit wins\n"
        "Exponential Trace SSR: growing stride with\n"
        "  loop-reset refinement and grazing fade\n"
        "Glossy Blend SSR: mirror/hemisphere roughness\n"
        "  blend, exponential stride\n"
        "Hi-Z Conservative SSR: standalone direct-depth\n"
        "  conservative DDA; needs no AO Hi-Z pyramid\n"
        "\n"
        "Pipeline: RTF prepass (thickness/roughness walk),\n"
        "trace with optional motion-validated temporal resolve,\n"
        "per-implementation Fresnel composite, history store.\n"
        "Hi-Z Conservative runs standalone and does not\n"
        "require Ambient Occlusion.\n"
        "\n"
        "Reflections always ray-marches: the Framework's Ray Tracing\n"
        "switch and its shared Ray Length / Camera FOV / Jitter settings\n"
        "do not apply here; use this effect's own Ray Length, Camera\n"
        "Field Of View and Jitter Pattern controls.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Reflections\0Adaptive Sampling\0Blending\0Film Grain\0Depth Buffer\0Motion Vectors\0Chromatic Aberration\0Debanding & Dithering\0Debug\0";
>
{
    pass SSRThickness    { VertexShader = PostProcessVS; PixelShader = EFX_SSR_RTFPS;      RenderTarget = EFX_SSR_RTF; }
    pass SSREstimate     { VertexShader = PostProcessVS; PixelShader = EFX_SSR_EstimatePS;  RenderTarget0 = EFX_SSR_Temporal; RenderTarget1 = EFX_SSR_HitNormals; }
    pass SSRComposite    { VertexShader = PostProcessVS; PixelShader = EFX_SSR_CompositePS; }
    pass SSRStoreHistory { VertexShader = PostProcessVS; PixelShader = EFX_SSR_StorePS;      RenderTarget = EchelonFX_ReflectionHistory; }
}
