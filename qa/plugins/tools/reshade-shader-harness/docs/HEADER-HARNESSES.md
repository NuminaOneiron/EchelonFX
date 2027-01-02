# Header-Harness Fixtures

## Problem

A shader package's `.fxh` headers are only validated when an in-tree `.fx`
effect includes them. Headers with **no in-tree consumer** — entire
library-only packages (`Warp-FX/`, `vort_Shaders/`, `VRToolkit/`, ...) and
unused library modules inside larger groups (`METEOR/MartysMods/mmx_*.fxh`,
`GShade-Shaders/Censor.fxh`, ...) — were previously invisible to the harness:
they never appeared in any group's dependency closure, never compiled, and
were never statically analyzed.

## Mechanism

- `harness list` treats every package directory containing `.fxh`/`.h` files
  as a group, even when it has no `.fx` effects.
- The `coverage.headers` quality gate (required) fails while any header under
  the group's own directory is not reachable from the group's validated entry
  set. The `_root` pseudo-group owns only the headers directly in the shaders
  root.
- A header gains coverage through a **header-harness fixture**: a thin includer
  effect stored outside the production tree, at

  ```
  qa/plugins/tools/reshade-shader-harness/fixtures/header-harnesses/<Group>/<Name>_Harness.fx
  ```

  `harness prepare` copies the group's fixtures into the sandbox under
  `Shaders/_harness/`, adds them to the entry set, and the normal pipeline
  (compile matrix across all 9 targets, preprocessing, static analysis,
  stress) validates them together with the production effects. Fixtures never
  displace production effects from the stress workload.
- Files that are not ReShade FX code (e.g. `Depth3D/Sentinel.fxh`, an
  INI-format data file consumed by the Depth3D add-on) cannot be covered by an
  includer; they are excluded with a documented reason in
  `config/harness.config.json` (`coverage.headerExclusions`).

## Fixture requirements

A fixture is authentic instrumentation, not a stub. It must:

1. **Provide exactly the environment a real consumer provides.** Study the
   header first: which macros must be defined before including it (version
   guards such as potatoFX's `P_OKLAB_VERSION_REQUIRE`), which includes it
   expects to already exist (`ReShade.fxh`), which samplers/textures/uniforms
   the includer must declare, and which namespace its API lives in.
2. **Exercise the public API, not just parse it.** Include the header and call
   a representative cross-section of its functions from a wrapper pixel shader
   so they are code-generated for every target. Headers that define complete
   pixel-shader entry points (e.g. `VRToolkitShaders.fxh`) should instead wire
   their entry points into a technique exactly like a real consumer does.
3. **Follow the standard pass shape:**

   ```hlsl
   pass
   {
       VertexShader = PostProcessVS;
       PixelShader = PS_Harness_Example;
   }
   ```

4. **Declare intent in a header comment** (purpose, environment notes) and use
   the reserved technique name prefix `__harness_` so reports clearly separate
   instrumentation from shipping shaders.
5. **Compile cleanly on all 9 targets** (`harness validate <Group>`) and pass
   every gate. Reference patterns: `fixtures/header-harnesses/potatoFX/Oklab_Harness.fx`
   (pure-function library, version-guard pinning, namespaces) and
   `fixtures/header-harnesses/Anagrama/sampling_Harness.fx` (sampler-providing
   consumer).

## Reports

The JSON report gains a `coverage` section listing the group's
`harnessEffects` (fixture paths) and any `uncoveredHeaders`. The manifest
records the same data per sandbox run (`harnessEffects`, `uncoveredHeaders`,
plus `macroDeclaredTextures` for texture dependencies discovered through
preprocessed units).

## Coverage model caveats

- Fixture wrappers give *codegen* coverage to the functions they call and
  *parse + type-check* coverage to everything else in the header (the ReShade
  FX compiler semantically validates every function body regardless of
  reachability).
- Fixtures are versioned harness files: golden snapshots and performance
  baselines include their techniques, so a fixture change is a deliberate,
  reviewable coverage-model change (re-baseline goldens after adding or
  changing fixtures).
