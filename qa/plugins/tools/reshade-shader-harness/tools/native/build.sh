#!/usr/bin/env bash
# Build the native Harness tools on Linux and stage them in
# tools/bin/<platform>/ (legacy tools/bin/ copies are kept for compatibility).
#
# No network access and no system-wide installs are performed.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
arch="$(uname -m)"
case "$arch" in
  x86_64|amd64) arch="x64" ;;
  aarch64|arm64) arch="arm64" ;;
esac
platform="linux-${arch}"
out="$root/tools/bin/$platform"
mkdir -p "$out"

echo "=== Harness native build ($platform) ==="
echo "Harness root: $root"
echo "Output:       $out"

build_one() {
  local name="$1"
  local dir="$here/$name"
  local bin="$dir/$name"
  # Rebuild only when no usable Harness copy exists, unless explicitly forced.
  # This keeps ordinary setup fast while still supporting clean source builds.
  if { [ "${FORCE_NATIVE_REBUILD:-0}" = "1" ] || [ ! -x "$root/tools/bin/$name" ]; } && [ -f "$dir/build.sh" ]; then
    echo ""
    echo "--- $name ---"
    # Source archives do not always preserve executable mode bits. Invoke the
    # checked-in Bash build script explicitly rather than silently skipping it.
    case "$name" in
      efx_catalog|efx_texresize)
        (cd "$dir" && bash ./build.sh "$bin")
        ;;
      *)
        (cd "$dir" && bash ./build.sh)
        ;;
    esac
  fi
  if [ -x "$bin" ]; then
    cp -f "$bin" "$out/$name"
    chmod +x "$out/$name"
    # Keep the legacy extensionless path working.
    cp -f "$bin" "$root/tools/bin/$name"
    chmod +x "$root/tools/bin/$name"
  elif [ -x "$root/tools/bin/$name" ]; then
    # Reuse an already-vendored portable binary when the native source output
    # is absent (for example, reshade-fxc in a compact source distribution).
    cp -f "$root/tools/bin/$name" "$out/$name"
    chmod +x "$out/$name"
  fi
}

# The compiler and EchelonFX asset tools are core dependencies. vkexec is an
# optional GPU execution host and can only be built when both the Vulkan loader
# and the vendored Vulkan headers are available.
for tool in reshade-fxc efx_texresize efx_catalog; do
  build_one "$tool"
done
vk_headers="$root/tools/bin/lavapipe/include/vulkan/vulkan_core.h"
vk_loader=""
for candidate in /lib/x86_64-linux-gnu/libvulkan.so.1 /usr/lib/x86_64-linux-gnu/libvulkan.so.1 /usr/lib/libvulkan.so.1; do
  if [ -e "$candidate" ]; then vk_loader="$candidate"; break; fi
done
if [ -e "$vk_headers" ] && [ -n "$vk_loader" ]; then
  build_one vkexec
else
  echo "--- vkexec skipped (optional): Vulkan headers or loader unavailable ---"
fi

echo ""
failed=0
for tool in reshade-fxc efx_catalog efx_texresize; do
  exe="$out/$tool"
  if [ ! -x "$exe" ]; then
    echo "missing or not executable: $exe"
    failed=1
    continue
  fi
  case "$tool" in
    vkexec)       probe=("$exe" self-check) ;;
    efx_catalog)  probe=("$exe" --self-test) ;;
    efx_texresize) probe=("$exe" --self-test) ;;
    *)            probe=("$exe" --version) ;;
  esac
  if ! "${probe[@]}" >/dev/null 2>&1; then
    echo "execution probe failed: $exe"
    failed=1
  fi
done
if [ -x "$out/vkexec" ] && ! "$out/vkexec" self-check >/dev/null 2>&1; then
  echo "execution probe failed: $out/vkexec"
  failed=1
fi

if [ "$failed" -ne 0 ]; then
  echo "=== Native build incomplete ==="
  exit 1
fi
echo "=== Native build complete: $out ==="
