# Reservoir Splatting research status

## Status

**Not implemented in the generic EchelonFX/ReShade path.** This is an explicit
feasibility boundary, not a screen-space approximation renamed as Reservoir
Splatting.

The current effects operate on ReShade's visible color/depth buffers and
EchelonFX's own screen-space ray marches. Those inputs do not expose the
renderer path state required for a paper-faithful forward reservoir splat:
primary-hit identity for previous-frame paths, the source path reservoir and
its target/PDF state, material/path attributes, and current-frame visibility
validation for reprojected primary hits.

The same boundary is stronger for Multi-Layer Reservoir Splatting. A standard
ReShade depth input represents the currently visible depth sample; a set of
depth-range masks over that sample is not a set of independently intersected
surface layers. EchelonFX therefore cannot reconstruct hidden intersections or
create valid per-layer path reservoirs from the generic depth input.

## Supported integration boundary

A future implementation would require a renderer-owned bridge/add-on that
publishes stable primary-hit IDs, per-path reservoirs and their sampling
metadata, current-frame visibility checks, and (for the multi-layer method)
multiple actual surface intersections or a renderer-produced layered buffer.
The consumer must preserve the source paper's estimator and reuse/MIS
contracts. Without that bridge, the feature must remain unavailable.

The existing EchelonFX radiance-reservoir resolve is a screen-space reuse
mechanism for already-computed estimates. It is not ReSTIR path resampling and
must not be described as Reservoir Splatting.

## Validation gate

Do not promote a renderer bridge based only on static compilation. Require
captured moving-camera scenes, disocclusion and thin-geometry cases, source
and target PDF checks, reservoir-weight invariants, temporal stability checks,
and a measured cost/memory comparison. For Multi-Layer Reservoir Splatting,
start with two real intersection layers and add a third only after the
additional memory and reconstruction benefit are measured.
