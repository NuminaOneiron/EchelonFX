# Vendored ReShade FX Compiler Sources

This directory contains an unmodified, pinned subset of the
[crosire/reshade](https://github.com/crosire/reshade) repository, used to build
the harness `reshade-fxc` command line compiler.

## Provenance

- **Upstream repository:** https://github.com/crosire/reshade
- **Pinned commit:** `18deaa52de0c425a78b329e9cb3c497281cd00ec`
  (release tag **v6.8.0**; updated by `harness update-deps`)
- **License:** BSD 3-Clause (see `LICENSE.ReShade.md`). Copyright (C) 2014
  Patrick Mours and contributors.
- **Selection date:** Vendored for the harness in its current form; do not edit
  files under `vendor/` -- all harness-specific code lives in `../src/`.

## Contents

| Path | Purpose |
|---|---|
| `source/effect_lexer.{cpp,hpp}` | ReShade FX lexer |
| `source/effect_token.hpp` | Token definitions |
| `source/effect_preprocessor.{cpp,hpp}` | C-style preprocessor (macro expansion, `#include`, conditionals) |
| `source/effect_parser.hpp`, `source/effect_parser_exp.cpp`, `source/effect_parser_stmt.cpp` | ReShade FX parser |
| `source/effect_symbol_table.{cpp,hpp}`, `source/effect_symbol_table_intrinsics.inl` | Symbol table + intrinsic definitions |
| `source/effect_expression.{cpp,hpp}` | Expression AST |
| `source/effect_module.hpp` | Module IR (textures, samplers, uniforms, techniques, entry points) |
| `source/effect_codegen.hpp` | Code generator interface + factories |
| `source/effect_codegen_hlsl.cpp` | HLSL code generator (shader models 30-66; also the base for DXBC/DXIL) |
| `source/effect_codegen_glsl.cpp` | GLSL code generator (OpenGL or Vulkan semantics) |
| `source/effect_codegen_spirv.cpp` | SPIR-V code generator (Vulkan) |
| `source/effect_codegen_dxbc.cpp` | DXBC code generator (Windows only; needs d3dcompiler) |
| `source/effect_codegen_dxil.cpp` | DXIL code generator (Windows only; needs DXC) |
| `source/com_ptr.hpp` | COM smart pointer used by the DXBC/DXIL backends |
| `tools/fxc.cpp.upstream` | The unmodified upstream command line tool our `src/harness_fxc.cpp` is derived from |
| `include/spirv.hpp`, `include/GLSL.std.450.h` | SPIRV-Headers (Khronos), needed by the SPIR-V backend (license: `include/LICENSE.SPIRV-Headers`) |

## Updating the vendor copy

1. Clone or fetch crosire/reshade at the desired commit.
2. Copy the files listed above from `source/`, `tools/fxc.cpp` (as
   `tools/fxc.cpp.upstream`) and `deps/spirv/include/spirv/unified1/{spirv.hpp,GLSL.std.450.h}`.
3. Update the pinned commit hash in this README and in any harness baseline
   goldens, then re-run `harness selftest` and a full validation sweep --
   compiler behavior changes can legitimately change results.

## Why vendored instead of cloned at build time

- Deterministic, reproducible builds with no network dependency.
- The pinned commit is the exact compiler revision the current shader tree was
  verified against (all effects compile under ReShade 6.8.0 runtime
  emulation, matching the ReShade release the shader tree targets), so harness
  results stay comparable across time. `harness update-deps` re-pins this to
  the latest upstream release and records it here and in version.h.
