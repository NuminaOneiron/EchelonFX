# API Compatibility Matrix

The compile matrix every group faces: 9 targets spanning Direct3D 9-12, OpenGL and Vulkan, each backed by the real vendored ReShade FX compiler with a faithful runtime emulation of that API's ReShade environment.

## The 9 targets (`config/targets.json`)

| Target | Label | Backend | Shader model | `__RENDERER__` | Required | Rationale |
|---|---|---|---|---|---|---|
| `d3d9-sm30` | Direct3D 9 (SM 3.0) | hlsl | 30 | `0x9000` | no | Legacy target. Most modern packages legitimately require SM4+ features (compute, gather, integer ops); failures are informational unless a package explicitly targets D3D9 |
| `d3d10-sm40` | Direct3D 10 (SM 4.0) | hlsl | 40 | `0xa000` | no | Feature level 10_0. Compute shaders are not available on D3D10 |
| `d3d11-sm41` | Direct3D 11 (SM 4.1) | hlsl | 41 | `0xb100` | no | Feature level 11_1 shader model 4.1 |
| `d3d11-sm50` | Direct3D 11 (SM 5.0) | hlsl | 50 | `0xb000` | **yes** | Primary desktop target. ReShade's most common runtime environment |
| `d3d12-sm60` | Direct3D 12 (SM 6.0) | hlsl | 60 | `0xc000` | no | HLSL-level validation of SM6.0 syntax. Real DXIL assembly additionally requires the DXC backend (Windows with DirectXShaderCompiler) |
| `d3d12-sm66` | Direct3D 12 (SM 6.6) | hlsl | 66 | `0xc000` | **yes** | Modern D3D12 target. Validated at HLSL codegen level on all platforms; DXIL assembly where DXC is available |
| `opengl-glsl` | OpenGL 4.6 (GLSL) | glsl | — | `0x14600` | **yes** | OpenGL GLSL code generation with desktop GL semantics |
| `vulkan-glsl` | Vulkan (GLSL, Vulkan semantics) | glsl (vulkan semantics) | — | `0x423000` | no | Vulkan-semantics GLSL generation (renderer = 0x20000 \| VK_API_VERSION_1_3) |
| `vulkan-spirv` | Vulkan (SPIR-V) | spirv | — | `0x423000` | **yes** | Full SPIR-V assembly of every entry point; the strongest static backend validation available |

Renderer encodings (from the crosire/reshade source): D3D9 = `0x9000`, D3D10 = `0xa000`, D3D11 = `0xb000`, D3D12 = `0xc000`, OpenGL = `0x10000 | (major << 12) | (minor << 8)`, Vulkan = `0x20000 | VK_API_VERSION`. OpenGL 4.6 = `0x14600`; Vulkan 1.3 = `0x423000`.

Four required targets cover the mainstream environments (D3D11, modern D3D12, OpenGL, Vulkan-SPIR-V). The five informational targets are compiled and reported on every run — their diagnostics are visible — but failures do not gate (see [QUALITY-GATES.md](QUALITY-GATES.md)).

## What compilation actually validates, per backend

Every target compiles through the **real ReShade FX compiler** (preprocessor, parser, symbol table, codegen) under `--validate`, which auto-assembles every module entry point. The difference is what code generation is exercised:

| Backend | What a pass validates | Where it is real |
|---|---|---|
| **HLSL (SM 30-66)** | Full FX-to-HLSL translation and semantic validation at the requested shader model; catches SM-gated syntax and intrinsic availability differences across D3D9/10/11/12 | Real everywhere (this is the base codegen) |
| **GLSL (OpenGL semantics)** | Full FX-to-GLSL translation with desktop GL semantics | Real everywhere |
| **GLSL (Vulkan semantics)** | Full FX-to-GLSL translation under Vulkan semantics (`--vulkan-semantics`; different entry-point and binding conventions) | Real everywhere |
| **SPIR-V** | **Full SPIR-V assembly of every entry point** — the module IR is emitted as SPIR-V binary words via the SPIRV-Headers definitions; the strongest static backend check | Real everywhere |
| **DXBC** | Real D3D bytecode assembly via D3DCompiler | **Windows only, with d3dcompiler**; elsewhere shimmed to HLSL codegen (honest fallback: full FX-to-HLSL translation and validation, no D3D bytecode) |
| **DXIL** | Real DXIL assembly via DXC | **Windows only, with DirectXShaderCompiler**; elsewhere shimmed to HLSL codegen |

Which backends were actually built is recorded per-build in `tools/bin/reshade-fxc.build.json` and surfaced by `harness doctor` and every report (e.g. on the verified Linux build: `hlsl: real, glsl: real, spirv: real, dxbc: shim-hlsl, dxil: shim-hlsl`). The Windows `build.ps1` probes for `d3dcompiler.lib` and `dxcompiler.lib` and enables the real DXBC/DXIL backends when found.

Note the current target matrix uses the `hlsl` backend for D3D9-12 (shader models 30-66); DXBC/DXIL binary generation is a build capability of the native tool used when real Windows backends are compiled in.

## Static portability rules

The portability analyzer tags constructs with the targets they affect. Per-target compile results remain the authoritative signal; these findings explain failures and flag divergent behavior:

| Rule | Fires on | Affected targets |
|---|---|---|
| `PORT-SM4-GATHER` (warning) | `tex2Dgather*` / `tex*Dgather*` intrinsics — require shader model 4+ | `d3d9-sm30` |
| `PORT-SM4-FETCH` (warning) | `tex*fetch` intrinsics — require shader model 4+ | `d3d9-sm30` |
| `PORT-SM4-BITWISE` (warning) | Integer bitwise operators `& \| ^ << >>` — require SM4+ integer ALU (SM3 has none) | `d3d9-sm30` |
| `PORT-COMPUTE-PASS` (warning) | A technique pass uses a compute shader — no compute on D3D9/D3D10, requires GL 4.3+ on OpenGL | `d3d9-sm30`, `d3d10-sm40`, `opengl-glsl<4.3` |
| `PORT-STORAGE-OBJECT` (info) | `storage*` object declarations — require compute/UAV support (D3D11+, GL 4.3+, Vulkan); the runtime gates UAV access on D3D11-class renderers | `d3d9-sm30`, `d3d10-sm40`, `opengl-glsl<4.3` |
| `PORT-DISCARD-IN-COMPUTE` (error) | `discard` inside a compute entry point — invalid in compute shaders | `*` (all) |
| `PORT-MSAA-REQUIRED` (info) | `tex2Dms`/`tex2Dmscmp` — only work when the bound texture is multisampled (MSAA back buffer) | `*` (runtime-conditional) |
| `PORT-CS-STORAGE-WRITE` (info) | `tex*Dstore` storage writes — require compute support | `d3d9-sm30`, `d3d10-sm40`, `opengl-glsl<4.3` |

Only findings that intersect **required** targets affect the `static.portability` gate; D3D9/D3D10-only findings never gate.

## Why D3D9/D3D10 are informational

Modern effect packages legitimately require SM4+ and compute features: gather4-based anti-aliasing (FXAA/SMAA variants), integer hashing (bitwise ops), compute-based effects (storage objects, `tex2Dstore`), depth-tooling that assumes reversed depth. Requiring `d3d9-sm30`/`d3d10-sm40` would fail nearly every contemporary package for reasons that are design decisions, not defects. The harness therefore compiles them and reports the results — including exactly which intrinsics/features block them — while gating only on targets a modern package must support. A project that explicitly targets legacy APIs can flip `required` in `config/targets.json` per group need (and `--strict` escalates informational failures for a single run).
