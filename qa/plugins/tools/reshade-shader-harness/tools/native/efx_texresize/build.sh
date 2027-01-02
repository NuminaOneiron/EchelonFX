#!/bin/sh
# Build the EchelonFX texture standardizer and metadata-preserving PNG optimizer.
# Usage: ./build.sh [output-path] (default: ./efx_texresize next to this script).
#
# An explicit output path is managed-build mode: compile without staging or
# modifying the separately packaged release executable.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
HARNESS_ROOT="$(cd "$DIR/../../.." && pwd)"
CODEBASE_ROOT="$(cd "$HARNESS_ROOT/../../../../" && pwd)"
HARNESS_BIN="$HARNESS_ROOT/tools/bin"
OUT="${1:-$DIR/efx_texresize}"

for CC in gcc clang cc tcc; do
    if command -v "$CC" >/dev/null 2>&1; then
        "$CC" -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE \
            -Wno-format-truncation -ffp-contract=off \
            -o "$OUT" "$DIR/efx_texresize.c" -lm
        echo "efx_texresize built with $CC -> $OUT"
        break
    fi
done
[ -x "$OUT" ] || { echo "no C compiler found (tried gcc, clang, cc, tcc)" >&2; exit 2; }

# Every build validates the PNG decode/resize/optimizer regression suite.
"$OUT" --self-test
if [ "${1:-}" != "" ]; then
    exit 0
fi

mkdir -p "$HARNESS_BIN"
if [ "$OUT" != "$HARNESS_BIN/efx_texresize" ]; then
    cp "$OUT" "$HARNESS_BIN/efx_texresize"
    chmod +x "$HARNESS_BIN/efx_texresize"
fi

# CI validates freshly built Harness tools without rewriting pinned release
# executables or their manifest hashes.
if [ "${EFX_SKIP_PORTABLE_PACKAGE:-0}" = "1" ]; then
    echo "portable Windows package refresh skipped (EFX_SKIP_PORTABLE_PACKAGE=1)"
    exit 0
fi

PACK_EXE_DIR="$CODEBASE_ROOT/Shaders/EchelonFX/Tools"
if command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    mkdir -p "$PACK_EXE_DIR"
    x86_64-w64-mingw32-gcc -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE \
        -ffp-contract=off -static -s -o "$PACK_EXE_DIR/efx_texresize.exe" \
        "$DIR/efx_texresize.c" -lm
elif command -v zig >/dev/null 2>&1; then
    mkdir -p "$PACK_EXE_DIR"
    zig cc -target x86_64-windows-gnu -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE \
        -ffp-contract=off -s -o "$PACK_EXE_DIR/efx_texresize.exe" \
        "$DIR/efx_texresize.c" -lm
else
    exit 0
fi
echo "portable exe rebuilt -> $PACK_EXE_DIR/efx_texresize.exe"
sha256sum "$PACK_EXE_DIR/efx_texresize.exe" |
    awk '{print "sha256 " $1 "  (update the documented hash in docs/ASSET-INVENTORY.md)"}'
