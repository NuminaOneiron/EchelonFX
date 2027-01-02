#!/bin/sh
# Build the EchelonFX lens-dirt texture standardizer and metadata-preserving PNG optimizer (no dependencies beyond
# the C runtime). Usage: ./build.sh [output-path]   (default: ./efx_texresize
# next to this script)
#
# When run WITHOUT an output-path argument, this script additionally refreshes
# the harness binary (qa/integrations/reshade/tools/bin/efx_texresize) and - if a Windows
# cross toolchain is available (x86_64-w64-mingw32-gcc, or zig via `zig cc`) -
# rebuilds the SHIPPED portable executable at
# Shaders/EchelonFX/Tools/efx_texresize.exe and prints its SHA-256 (update the
# documented hash in qa/integrations/reshade/docs/ASSET-INVENTORY.md after a rebuild).
#
# -ffp-contract=off keeps the Lanczos3 weight math bit-identical across
# hosts/optimizers so the tool's outputs stay byte-deterministic.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-$DIR/efx_texresize}"
for CC in gcc clang cc tcc; do
    if command -v "$CC" >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        "$CC" -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE -Wno-format-truncation \
            -ffp-contract=off -o "$OUT" "$DIR/efx_texresize.c" -lm
        echo "efx_texresize built with $CC -> $OUT"
        break
    fi
done
[ -x "$OUT" ] || { echo "no C compiler found (tried gcc, clang, cc, tcc)" >&2; exit 2; }

# Run the native PNG decode/resize/optimizer regression suite on every build.
"$OUT" --self-test

[ "$1" != "" ] && exit 0   # explicit output path: build only, no side trips

# Keep the harness-side copy in sync.
ROOT="$(cd "$DIR/../../../../../../" && pwd)"
if [ "$OUT" != "$ROOT/qa/integrations/reshade/tools/bin/efx_texresize" ]; then
    mkdir -p "$ROOT/qa/integrations/reshade/tools/bin"
    cp "$OUT" "$ROOT/qa/integrations/reshade/tools/bin/efx_texresize"
    echo "harness binary refreshed -> $ROOT/qa/integrations/reshade/tools/bin/efx_texresize"
fi

# CI must validate freshly built harness tools without rewriting the pinned
# release executable or its manifest hash. Release builds retain the default
# packaging behavior when this opt-out is not set.
if [ "${EFX_SKIP_PORTABLE_PACKAGE:-0}" = "1" ]; then
    echo "portable Windows package refresh skipped (EFX_SKIP_PORTABLE_PACKAGE=1)"
    exit 0
fi

# Rebuild + reship the portable Windows executable when a cross toolchain exists.
PACK_EXE_DIR="$ROOT/Shaders/EchelonFX/Tools"
if command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    mkdir -p "$PACK_EXE_DIR"
    x86_64-w64-mingw32-gcc -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE -ffp-contract=off -static -s \
        -o "$PACK_EXE_DIR/efx_texresize.exe" "$DIR/efx_texresize.c" -lm
elif command -v zig >/dev/null 2>&1; then
    mkdir -p "$PACK_EXE_DIR"
    zig cc -target x86_64-windows-gnu -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE -ffp-contract=off -s \
        -o "$PACK_EXE_DIR/efx_texresize.exe" "$DIR/efx_texresize.c" -lm
else
    exit 0   # no cross toolchain: the previously shipped exe stays in place
fi
echo "portable exe rebuilt -> $PACK_EXE_DIR/efx_texresize.exe"
sha256sum "$PACK_EXE_DIR/efx_texresize.exe" | awk '{print "sha256 " $1 "  (update the documented hash in qa/integrations/reshade/docs/ASSET-INVENTORY.md)"}'
