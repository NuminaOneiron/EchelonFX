/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \ | '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_\___/|_|\___/|_| |_|_|   /_/\_\

MIT License

Copyright (c) 2026 Numina Oneiron

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

===============================================================================

EchelonFX | Platform

The platform capability contract: the single source of truth for renderer
identity, device-feature gates and the canonical color-space constants every
EchelonFX capability consumes. Compute, storage, 3D textures and
half-precision capabilities are not uniformly available across the nine
compile targets, so the capability macros below let device-specific paths
compile everywhere with a pixel-shader fallback.

===============================================================================*/
/*
 * Provenance of every fact encoded here (verified, not folklore):
 *   - Renderer encodings: the ReShade runtime and the suite's offline
 *     compile driver both define __RENDERER__ as a decimal string; the
 *     encodings are
 *     D3D9 = 0x9000, D3D10 = 0xA000, D3D11 = 0xB000 (SM 5.0) / 0xB100
 *     (SM 4.1), D3D12 = 0xC000, OpenGL = 0x10000 | (major << 12) | (minor
 *     << 8), Vulkan = 0x20000 | VK_API_VERSION.
 *   - Compute: the 'shader' / 'numthreads' entry-point attributes are parsed
 *     by the pinned compiler; compute passes have no
 *     D3D9/D3D10 device path and need OpenGL 4.3+.
 *   - Storage / atomics: tex*Dstore storage writes and the atomic* texture
 *     intrinsics share the compute floors.
 *   - 3D textures: texture3d is a compiler-level feature since ReShade 5.9
 *     on every backend; the D3D9 device backend creates texture_3d resource
 *     views (D3D9 volume textures exist). Rendering INTO 3D slices is not
 *     exercised by the suite yet - any future 3D-LUT writer must verify the
 *     slice-write path on all four required targets first.
 *   - f16tof32 / f32tof16: emitted as the raw HLSL intrinsic (SM 3.0 has no
 *     half ALU - D3D9 is excluded), packHalf2x16 / unpackHalf2x16 on GLSL and
 *     GLSLstd450 (Un)packHalf2x16 on SPIR-V.
 *   - ddx_coarse / ddx_fine: graceful everywhere - the HLSL emitter
 *     auto-degrades to plain ddx below shader model 5.0, GLSL emits
 *     dFdxCoarse / dFdxFine, SPIR-V adds the DerivativeControl capability.
 *   - Color spaces: BUFFER_COLOR_SPACE carries the reshade::api::color_space
 *     value; the runtime maps srgb / scrgb / hdr10_pq / hdr10_hlg explicitly
 *     and leaves unknown (0) as the defensive default.
 *
 * Contract status: this block is the platform-contract twin of the suite's
 * contract-required framework APIs. It is deliberately NOT deleted for having
 * no shader-side caller beyond the color-space constants - the compute /
 * storage / 3D consumers arrive with future work - and the source-contract
 * validator pins these exact definitions so a silent capability-boundary
 * drift fails validation instead of shipping.
 *
 * Backward compatibility: every runtime-facing construct this suite consumes
 * (the ui_category_toggle / noedit / nosave annotations, the screenshot
 * special uniform source) degrades gracefully on ReShade versions older than
 * the development pin - unknown annotations read as zero, unknown special
 * sources never set their uniform - so no capability here RAISES the suite's
 * minimum runtime version.
 */
#pragma once

#include "ReShade.fxh"

// ---------------------------------------------------------------------------
// Renderer identity. The runtime emits __RENDERER__ as a decimal string, so
// every comparison uses decimal literals (the hex encodings are documented
// beside each constant).
// A host that predates the macro leaves it undefined; the defensive default 0
// marks every API gate false. That is the conservative direction by design:
// the gates only unlock additive capability paths and never gate existing
// behavior.
// ---------------------------------------------------------------------------
#ifndef __RENDERER__
#define __RENDERER__ 0
#endif

#define EFX_API_D3D9   (__RENDERER__ >= 36864 && __RENDERER__ < 40960)   // 0x9000 - 0x9FFF (the range form every other gate uses; the exact-match form lost D3D9 capability detection when the runtime OR'ed a sub-version into the low bits)
#define EFX_API_D3D10  (__RENDERER__ == 40960)                       // 0xA000
#define EFX_API_D3D11  (__RENDERER__ >= 45056 && __RENDERER__ < 49152)  // 0xB000 / 0xB100
#define EFX_API_D3D12  (__RENDERER__ >= 49152 && __RENDERER__ < 65536)  // 0xC000
#define EFX_API_OPENGL (__RENDERER__ >= 65536 && __RENDERER__ < 131072) // 0x10000 | version
#define EFX_API_VULKAN (__RENDERER__ >= 131072)                      // 0x20000 | version

// ---------------------------------------------------------------------------
// Feature gates. EFX_HAS_COMPUTE also covers storage objects and texture
// atomics - all three share the exact device floors (D3D11-class and newer,
// Vulkan, OpenGL 4.3+; 0x14300 = OpenGL 4.3 encoded). EFX_HAS_TEXTURE3D and
// EFX_HAS_COARSE_DERIVATIVES are compiler-level facts at the pinned version:
// texture3d exists on every backend since ReShade 5.9 (the D3D9 runtime
// creates volume-texture views; see the slice-write caveat above), and the
// coarse/fine derivative intrinsics degrade to plain ddx/ddy below HLSL
// shader model 5.0. EFX_HAS_F16 excludes D3D9 only: SM 3.0 has no half ALU,
// so the compiler emits the raw f16tof32/f32tof16 intrinsic that SM 3.0
// cannot assemble.
// ---------------------------------------------------------------------------
#define EFX_OPENGL_VERSION   (__RENDERER__ - 65536)
#define EFX_HAS_COMPUTE      (EFX_API_D3D11 || EFX_API_D3D12 || EFX_API_VULKAN || (EFX_API_OPENGL && EFX_OPENGL_VERSION >= 17152)) // 0x4300 = (GL major << 12 | minor << 8); GL 4.3 = 0x10000 base + 0x4300
#define EFX_HAS_STORAGE      EFX_HAS_COMPUTE
#define EFX_HAS_ATOMICS      EFX_HAS_COMPUTE
#define EFX_HAS_TEXTURE3D    1
#define EFX_HAS_F16          (!EFX_API_D3D9)
#define EFX_HAS_COARSE_DERIVATIVES 1

// ---------------------------------------------------------------------------
// Canonical color-space constants. BUFFER_COLOR_SPACE carries the
// reshade::api::color_space value (unknown 0, srgb 1, scrgb 2, hdr10_pq 3,
// hdr10_hlg 4). The Debanding & Dithering stage in EchelonFX_Common.fxh is
// the reference consumer: the resolved output bit depth keys on scRGB (FP16
// pipeline) and the HDR10 encodings (10-bit quantization) through these
// constants instead of raw integer literals.
// ---------------------------------------------------------------------------
#define EFX_CS_UNKNOWN   0
#define EFX_CS_SRGB      1
#define EFX_CS_SCRGB     2
#define EFX_CS_HDR10_PQ  3
#define EFX_CS_HLG       4

// True when the back buffer carries one of the HDR encodings (scRGB linear or
// the 10-bit PQ/HLG pairs). Compile-time: the space is part of the effect
// permutation, so this is a constant expression, not a uniform read.
#if BUFFER_COLOR_SPACE == EFX_CS_SCRGB || BUFFER_COLOR_SPACE == EFX_CS_HDR10_PQ || BUFFER_COLOR_SPACE == EFX_CS_HLG
#define EFX_BUFFER_IS_HDR 1
#else
#define EFX_BUFFER_IS_HDR 0
#endif
