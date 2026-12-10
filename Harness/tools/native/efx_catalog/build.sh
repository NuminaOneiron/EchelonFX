#!/bin/sh
# Build the EchelonFX catalog and its texture-resizer companion.
# Usage: ./build.sh [output-path]   (default: ./efx_catalog next to this script)
#
# When run WITHOUT an output-path argument, this script additionally refreshes
# the harness binary (Harness/tools/bin/efx_catalog) and - if a Windows cross
# toolchain is available (x86_64-w64-mingw32-gcc, or zig via `zig cc`) -
# rebuilds the SHIPPED portable executable at
# Shaders/EchelonFX/Tools/efx_catalog.exe and prints its SHA-256 (the pin in
# Shaders/EchelonFX/effect-catalog.json -> catalogTool.portableExecutable must
# be updated after a rebuild).
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../../../.." && pwd)"
OUT="${1:-$DIR/efx_catalog}"
sh "$DIR/../efx_texresize/build.sh" "$DIR/../efx_texresize/efx_texresize"
mkdir -p "$ROOT/Harness/tools/bin"
cp "$DIR/../efx_texresize/efx_texresize" "$ROOT/Harness/tools/bin/efx_texresize"
chmod +x "$ROOT/Harness/tools/bin/efx_texresize"
for CC in gcc clang cc tcc; do
    if command -v "$CC" >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        "$CC" -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE -Wno-format-truncation -o "$OUT" "$DIR/efx_catalog.c"
        echo "efx_catalog built with $CC -> $OUT"
        break
    fi
done
[ -x "$OUT" ] || { echo "no C compiler found (tried gcc, clang, cc, tcc)" >&2; exit 2; }

[ "$1" != "" ] && exit 0   # explicit output path: build only, no side trips

# Keep the harness-side copy in sync (the freshness gate looks there first).
ROOT="$(cd "$DIR/../../../.." && pwd)"
if [ "$OUT" != "$ROOT/Harness/tools/bin/efx_catalog" ]; then
    mkdir -p "$ROOT/Harness/tools/bin"
    cp "$OUT" "$ROOT/Harness/tools/bin/efx_catalog"
    chmod +x "$ROOT/Harness/tools/bin/efx_catalog"
    echo "harness binary refreshed -> $ROOT/Harness/tools/bin/efx_catalog"
fi

# Exercise catalog generation, companion discovery and tier tests using the
# exact paired Linux binaries staged above. Fixture-root operations are
# isolated under the native tool's temporary self-test directory.
EFX_TEXRESIZE_TOOL="$ROOT/Harness/tools/bin/efx_texresize" "$ROOT/Harness/tools/bin/efx_catalog" --self-test

# Rebuild + reship the portable Windows executable when a cross toolchain exists.
PACK_EXE_DIR="$ROOT/Shaders/EchelonFX/Tools"
if command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    mkdir -p "$PACK_EXE_DIR"
    x86_64-w64-mingw32-gcc -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE -static -s \
        -o "$PACK_EXE_DIR/efx_catalog.exe" "$DIR/efx_catalog.c"
elif command -v zig >/dev/null 2>&1; then
    mkdir -p "$PACK_EXE_DIR"
    zig cc -target x86_64-windows-gnu -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE -s \
        -o "$PACK_EXE_DIR/efx_catalog.exe" "$DIR/efx_catalog.c"
else
    exit 0   # no cross toolchain: the previously shipped exe stays in place
fi
echo "portable exe rebuilt -> $PACK_EXE_DIR/efx_catalog.exe"
sha256sum "$PACK_EXE_DIR/efx_catalog.exe" | awk '{print "sha256 " $1 "  (update catalogTool.portableExecutable.sha256 in effect-catalog.json)"}'
