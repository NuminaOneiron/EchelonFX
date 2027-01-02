#!/bin/sh
# Build the EchelonFX catalog and its texture-resizer companion.
# Usage: ./build.sh [output-path] (default: ./efx_catalog next to this script).
#
# An explicit output path is managed-build mode: compile without staging or
# modifying the separately packaged release executables.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
HARNESS_ROOT="$(cd "$DIR/../../.." && pwd)"
CODEBASE_ROOT="$(cd "$HARNESS_ROOT/../../../../" && pwd)"
HARNESS_BIN="$HARNESS_ROOT/tools/bin"
OUT="${1:-$DIR/efx_catalog}"
COMPANION="$DIR/../efx_texresize/efx_texresize"

# Reuse a companion built by the native orchestrator; standalone builds create
# the matching binary on demand.
if [ ! -x "$COMPANION" ]; then
    sh "$DIR/../efx_texresize/build.sh" "$COMPANION"
fi

for CC in gcc clang cc tcc; do
    if command -v "$CC" >/dev/null 2>&1; then
        "$CC" -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE \
            -Wno-format-truncation -o "$OUT" "$DIR/efx_catalog.c"
        echo "efx_catalog built with $CC -> $OUT"
        break
    fi
done
[ -x "$OUT" ] || { echo "no C compiler found (tried gcc, clang, cc, tcc)" >&2; exit 2; }

# The shared native orchestrator owns platform-bin and compatibility staging.
if [ "${1:-}" != "" ]; then
    exit 0
fi

mkdir -p "$HARNESS_BIN"
if [ "$OUT" != "$HARNESS_BIN/efx_catalog" ]; then
    cp "$OUT" "$HARNESS_BIN/efx_catalog"
    chmod +x "$HARNESS_BIN/efx_catalog"
fi
cp "$COMPANION" "$HARNESS_BIN/efx_texresize"
chmod +x "$HARNESS_BIN/efx_texresize"

# Exercise catalog generation and companion discovery against this exact pair.
EFX_TEXRESIZE_TOOL="$HARNESS_BIN/efx_texresize" \
    "$HARNESS_BIN/efx_catalog" --self-test

# CI must not replace the separately pinned portable Windows release pair.
if [ "${EFX_SKIP_PORTABLE_PACKAGE:-0}" = "1" ]; then
    echo "portable Windows package refresh skipped (EFX_SKIP_PORTABLE_PACKAGE=1)"
    exit 0
fi

PACK_EXE_DIR="$CODEBASE_ROOT/Shaders/EchelonFX/Tools"
if command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    mkdir -p "$PACK_EXE_DIR"
    x86_64-w64-mingw32-gcc -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE \
        -ffp-contract=off -static -s -o "$PACK_EXE_DIR/efx_texresize.exe" \
        "$DIR/../efx_texresize/efx_texresize.c" -lm
    x86_64-w64-mingw32-gcc -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE \
        -static -s -o "$PACK_EXE_DIR/efx_catalog.exe" "$DIR/efx_catalog.c"
elif command -v zig >/dev/null 2>&1; then
    mkdir -p "$PACK_EXE_DIR"
    zig cc -target x86_64-windows-gnu -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE \
        -ffp-contract=off -s -o "$PACK_EXE_DIR/efx_texresize.exe" \
        "$DIR/../efx_texresize/efx_texresize.c" -lm
    zig cc -target x86_64-windows-gnu -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE \
        -s -o "$PACK_EXE_DIR/efx_catalog.exe" "$DIR/efx_catalog.c"
else
    exit 0
fi

echo "portable exe pair rebuilt -> $PACK_EXE_DIR"
sha256sum "$PACK_EXE_DIR/efx_catalog.exe" |
    awk '{print "catalog sha256 " $1 "  (update catalogTool.portableExecutable.sha256 in effect-catalog.json)"}'
sha256sum "$PACK_EXE_DIR/efx_texresize.exe" |
    awk '{print "resizer sha256 " $1 "  (update catalogTool.portableTextureResizer.sha256 in effect-catalog.json)"}'
