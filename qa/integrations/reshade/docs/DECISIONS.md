# Architecture Decision Records

Concise records of decisions that materially constrain EchelonFX and its
validation workflow. The current limits are summarized in [LIMITATIONS.md](LIMITATIONS.md); the full
implementation chronology remains in [history/LIMITATIONS-CHRONOLOGY.md](history/LIMITATIONS-CHRONOLOGY.md). This file records accepted and deferred decisions.

## ADR-001 — Local Chroma fallback owns the neutral black-pixel case

**Status:** Accepted

`EFX_VCore_LocalChroma` is the preset for the zero-radius local sample. The
`EFX_VCore_DominantChroma` path remains reserved for Color Adaptation. When a
pixel has no defined chroma, the local preset resolves to neutral white rather
than black so it cannot tint fog, dust or bokeh. See the [Chroma fallback
round](history/LIMITATIONS-CHRONOLOGY.md#round-local-chroma-fallback-correctness-and-hardcoded-constant-audit).

## ADR-002 — Framework Motion Vectors are opt-in

**Status:** Accepted

The shared Motion Vectors provider ships disabled by default. Consumers may
opt into publication through the Framework contract; temporal effects do not
silently enable the provider or independently estimate motion. See the
[Motion Vectors default round](history/LIMITATIONS-CHRONOLOGY.md#round-chroma-preset-ghosting-fix-and-motion-vectors-default).

## ADR-003 — Compile-time quality is tested independently from runtime combos

**Status:** Accepted

`EFX_KERNEL_QUALITY` is a bounded compile-time fallback with four supported
tiers: `0` Performance, `1` Balanced (default), `2` Quality and `3` Ultra. For
each EchelonFX effect, the static permutation gate compiles every tier against
each `_Implementation` and `_RTImplementation` selector value independently while forcing a local `_Quality` combo
to `Global` when that item exists. A separate lane continues to compile every
runtime `_Quality` and `_Implementation` combo value as an independent default.
The generated sources are temporary same-directory copies and are removed
regardless of compile outcome.

This is compile coverage only: it proves each preprocessor path and selector
default compiles on the representative required target. It does not prove GPU
execution, visual fidelity or runtime UI/preset behavior.

## ADR-004 — Ambient Occlusion remains full-resolution

**Status:** Deferred half-resolution proposal; current full-resolution design
is retained.

The GTAO estimate currently runs at full resolution. A half-resolution
estimate with bilateral upsample is a documented performance opportunity
(roughly one quarter as many pixels at the same per-pixel sample budget), but
no perceptual comparison has established that the reconstruction preserves
silhouette/contact detail across the shipped AO implementations. The proposal
remains deferred until representative captures, an edge-aware upsample review
and measured device timings are available. No half-resolution AO conversion is
approved by this record.

See the [AO architecture review](history/LIMITATIONS-CHRONOLOGY.md#twenty-first-hardening-pass--2026-10-22-echelonfx-ambientocclusion-architecture-review-round) and the in-source [GTAO opportunity](../../../../Shaders/EchelonFX/Lighting/EchelonFX_AmbientOcclusion.fx).

## ADR-005 — Global Illumination remains full-resolution

**Status:** Deferred half-resolution proposal; current full-resolution design
is retained.

The RTGI estimate currently runs at full resolution. Half-resolution
estimation with depth-aware upsample is documented as a potential ~4x Ultra
pixel-work reduction, but the project has no captures that establish whether
contact lighting and thin geometry survive the reconstruction. SSGI also
retains its documented zero-private-texture design; adding a separate radiance
mip/copy chain was declined because it adds a full-resolution copy and
downsample passes. Any future half-resolution GI design must account for both
reconstruction quality and its texture/pass footprint, and must be evaluated
with captures and real GPU timings before adoption.

See the [SSGI architecture review](history/LIMITATIONS-CHRONOLOGY.md#twenty-second-hardening-pass--2026-10-22-echelonfx-ssgi-architecture-review-round) and the in-source [RTGI opportunity](../../../../Shaders/EchelonFX/Lighting/EchelonFX_GlobalIllumination.fx).

## ADR-006 — Screen-Space Reflections remain full-resolution

**Status:** Deferred half-resolution proposal; current full-resolution design
is retained.

The active SSR trace is full-resolution. A half-resolution estimate with
depth-aware upsample and roughness-based early-out is documented as a
potential ~4x Ultra pixel-work reduction, but it has not been validated
against silhouette/reflection edges or mirror-smooth receivers. An earlier
half-resolution temporal target was removed in favor of full-resolution
`EFX_SSR_Temporal` and `EFX_SSR_History`; that correction is not superseded by
the later performance note. Any new half-resolution variant requires explicit
capture review, edge/reprojection analysis and measured GPU timing.

See the [full-resolution SSR correction](history/LIMITATIONS-CHRONOLOGY.md#lighting-overhaul-round-ssgi--ssr--ao--raytracingfhx--temporal-contract-correction-three-ports-removal-completion) and the in-source [SSR opportunity](../../../../Shaders/EchelonFX/Lighting/EchelonFX_Reflections.fx).
