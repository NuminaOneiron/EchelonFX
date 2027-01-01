#!/usr/bin/env bash
# Build the harness ReShade FX compiler (reshade-fxc) on Linux.
#
# Requirements: a C++20 compiler (g++ >= 11 or clang++ >= 14) and bash.
# No CMake, no network access, no system dependencies: everything needed is
# vendored under vendor/.
#
# Output: ../../bin/reshade-fxc  plus reshadefx.build.json describing what
# was built (DXBC/DXIL are shimmed to the HLSL backend on Linux).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

CXX="${CXX:-g++}"
if ! command -v "$CXX" >/dev/null 2>&1; then
    for candidate in g++-14 g++-13 g++-12 g++-11 clang++; do
        if command -v "$candidate" >/dev/null 2>&1; then
            CXX="$candidate"
            break
        fi
    done
fi
if ! command -v "$CXX" >/dev/null 2>&1; then
    echo "error: no C++20 compiler found (tried g++, g++-14..g++-11, clang++)" >&2
    exit 3
fi

OUT_DIR="$HERE/../../bin"
mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/reshade-fxc"

CXXFLAGS=(-std=c++20 -O2 -DNDEBUG -I"$HERE/src" -I"$HERE" -I"$HERE/vendor/source" -I"$HERE/vendor/include")

SOURCES=(
    "$HERE/src/harness_fxc.cpp"
    "$HERE/src/shim_dxbc_dxil.cpp"
    "$HERE/vendor/source/effect_lexer.cpp"
    "$HERE/vendor/source/effect_preprocessor.cpp"
    "$HERE/vendor/source/effect_parser_exp.cpp"
    "$HERE/vendor/source/effect_parser_stmt.cpp"
    "$HERE/vendor/source/effect_symbol_table.cpp"
    "$HERE/vendor/source/effect_expression.cpp"
    "$HERE/vendor/source/effect_codegen_hlsl.cpp"
    "$HERE/vendor/source/effect_codegen_glsl.cpp"
    "$HERE/vendor/source/effect_codegen_spirv.cpp"
)

echo "Building reshadefx with $CXX ..."
# shellcheck disable=SC2086
"$CXX" "${CXXFLAGS[@]}" "${SOURCES[@]}" -o "$OUT"

"$OUT" --version

cat > "$HERE/reshadefx.build.json" <<EOF
{
  "tool": "reshade-fxc",
  "platform": "linux",
  "compiler": "$("$CXX" --version | head -1)",
  "backends": {
    "hlsl": "real",
    "glsl": "real",
    "spirv": "real",
    "dxbc": "shim-hlsl",
    "dxil": "shim-hlsl"
  },
  "dxbc_note": "DXBC/DXIL generation requires Windows D3D APIs; on Linux requests are validated through the HLSL code generator instead (full FX->HLSL translation and semantic validation, no D3D bytecode)."
}
EOF

echo "Build OK: $OUT"
# Also publish build info next to the binary so the harness can report which
# backends were actually built.
cp "$HERE/reshadefx.build.json" "$OUT.build.json"
