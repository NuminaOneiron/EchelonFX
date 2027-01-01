#!/usr/bin/env bash
# build.sh — compile the vkexec execution host.
#
# Requires: gcc, the vendored Vulkan C headers (../bin/lavapipe/include),
# and a system Vulkan loader (libvulkan.so.1 — checked by gpu-doctor.ts).
# Produces: ../../bin/vkexec
#
# The binary is vendored in tools/bin (like reshade-fxc, glslang,
# spirv-tools); this script exists for provenance and rebuilds.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INC="$HERE/../../bin/lavapipe/include"
OUT="$HERE/../../bin/vkexec"
LOADER=""
for cand in /lib/x86_64-linux-gnu/libvulkan.so.1 /usr/lib/x86_64-linux-gnu/libvulkan.so.1 /usr/lib/libvulkan.so.1; do
  if [ -e "$cand" ]; then LOADER="$cand"; break; fi
done
[ -n "$LOADER" ] || { echo "error: libvulkan.so.1 (loader) not found" >&2; exit 1; }
[ -e "$INC/vulkan/vulkan_core.h" ] || { echo "error: vendored headers missing at $INC" >&2; exit 1; }
gcc -O2 -std=c11 -Wall -Wextra -Wno-unused-parameter \
  -I"$INC" -o "$OUT" "$HERE/vkexec.c" "$LOADER" -lm
echo "built $OUT"
