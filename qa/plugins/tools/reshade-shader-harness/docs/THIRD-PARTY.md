# Third-party sources and dependencies

The Harness CLI is self-contained at runtime: no npm packages, package lock, network access or external services are required. EchelonFX runtime textures are stored as ordinary files under `Textures/EchelonFX/`; no secondary package format or restorer dependency is used.

## Vendored compiler

**ReShade FX compiler** — [crosire/reshade](https://github.com/crosire), pinned to `7bf9de8b33bcc76c3177007e65d73c72dd0f34c0` (BSD-3-Clause; Patrick Mours and contributors). The subset in `tools/native/reshade-fxc/vendor/` supplies the preprocessor, lexer, parser, symbol table, IR and HLSL/GLSL/SPIR-V code generators. `vendor/tools/fxc.cpp.upstream` preserves the upstream CLI source extended by `src/harness_fxc.cpp`. Vendor files are not edited; update only with a new pinned hash and a full validation sweep. See `vendor/README.md` and `LICENSE.ReShade.md`.

**SPIRV-Headers** — Khronos instruction/enum and GLSL.std.450 definitions. Only `vendor/include/spirv.hpp` and `vendor/include/GLSL.std.450.h` are included; see `vendor/include/LICENSE.SPIRV-Headers` (MIT-style).

## Runtime and build requirements

- **CLI runtime:** a recent Bun release, or Node.js >= 22.6. The launchers select `--experimental-strip-types` for Node 22.6–22.17 and 23.0–23.5; Node 22.18+ and 23.6+ enable type stripping by default. The package engine range matches the minimum. The CLI uses Node built-ins only (`fs`, `path`, `zlib`, `crypto`, `child_process`, `os`).
- **Native compiler build:** C++20; g++ >= 11, clang++ >= 14, or MSVC 2019+ from a Developer Command Prompt. On Windows, `build.ps1` optionally uses `d3dcompiler.lib` and `dxcompiler.lib` for real DXBC/DXIL; without them those targets use the documented HLSL shim.
- **EchelonFX native tools:** `efx_catalog` and `efx_texresize` are standalone C99 tools with no third-party library dependency. Build them with `qa/plugins/tools/reshade-shader-harness/tools/native/efx_catalog/build.sh` (or `build.cmd` on Windows); the paired script builds and stages both tools.
- **Repository audit scripts:** Python >= 3.10, standard library only. Python is used by EchelonFX validation/resource audits, not by the core CLI.
- **Optional git:** used by `harness promote --apply` for branch creation and `git apply --check`/`git apply`. Outside a Git worktree, the harness uses its built-in patch applier.

## Restored texture provenance

These files restore authentic shader-package assets that were referenced but absent from the distribution tree:

| Asset | Source | Verification |
|---|---|---|
| `Textures/mcnoise.png` | crosire/reshade history, `0d452dc^` | Byte-identical to the independently preserved GShade copy (`sha256 71b1b051e527430e…`); 1920×1080 RGB. |
| `Textures/mcmask.png` | crosire/reshade, commit `bec535b` (Nov 2015) | Authentic Framework-era asset; 64×64 RGB. ReShade resizes loaded textures to declared dimensions. |
| `Textures/UIMask.png` | crosire/reshade history, `0d452dc^` | Official example HUD mask; 960×540 1-bit colormap PNG (`sha256 f0ba9e5bf9cb57c7…`). |
| `Textures/ZN/ZNbluenoise512.png` | Zenteon/ZN_FX `main` | Official referenced texture; 512×512 RGBA (`sha256 76a50cd792e4924a…`). The in-tree ZN shaders are GPL-3.0. |

No other texture assets were added or synthesized.

## Not required

Core CLI operation does not require Python, CMake, a GPU, drivers, a display server, a container runtime or network access. Python is needed only for the repository-level EchelonFX audits; a C++20 toolchain is needed only when rebuilding the native compiler.
