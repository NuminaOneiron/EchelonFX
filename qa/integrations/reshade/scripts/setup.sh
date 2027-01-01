#!/usr/bin/env bash
# One-command environment setup for the ReShade shader test harness
# (Linux / macOS; Windows uses scripts/setup.ps1).
#
# Steps:
#   1. Detect a JS runtime: Bun, or Node.js >= 22.6 (required by the harness CLI).
#   2. Build the native ReShade FX compiler (tools/native/reshade-fxc/build.sh)
#      -> tools/bin/reshade-fxc + tools/bin/reshade-fxc.build.json.
#   3. Show the harness environment report (`harness doctor`).
#   4. Run the harness self-test suite (`harness selftest`, must pass).
#
# Usage:
#   scripts/setup.sh               full setup (runtime check + native build)
#   scripts/setup.sh --skip-build  skip the C++ build when the compiler binary
#                                  already exists (used by ci/run-local.sh)
#
# Exit codes (harness convention): 0 = ready, 1 = selftest failures,
# 2 = usage error, 3 = environment missing, 4 = internal error.
#
# Works when invoked from any directory: all paths are resolved relative to
# this script's location.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
FXC_BIN="$ROOT/tools/bin/reshade-fxc"
HARNESS="$ROOT/tools/harness/bin/harness"

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

SKIP_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=1 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "error: unknown argument '$arg'" >&2
      echo "usage: scripts/setup.sh [--skip-build]" >&2
      exit 2
      ;;
  esac
done

echo "== ReShade shader harness setup =="

# --- 1. JS runtime: Bun, or Node.js >= 22.6 ------------------------------------
BUN_BIN=""
NODE_BIN=""
RUNTIME_DESC=""

if command -v bun >/dev/null 2>&1; then
  BUN_BIN="$(command -v bun)"
  RUNTIME_DESC="bun $(bun --version 2>/dev/null || echo '?') [$BUN_BIN]"
elif command -v node >/dev/null 2>&1; then
  IFS=. read -r NODE_MAJOR NODE_MINOR _ < <(node -p 'process.versions.node' 2>/dev/null || echo 0.0.0)
  NODE_MAJOR=${NODE_MAJOR:-0}
  NODE_MINOR=${NODE_MINOR:-0}
  if [ "$NODE_MAJOR" -gt 22 ] || { [ "$NODE_MAJOR" -eq 22 ] && [ "$NODE_MINOR" -ge 6 ]; }; then
    NODE_BIN="$(command -v node)"
    RUNTIME_DESC="node $(node --version 2>/dev/null || echo '?') [$NODE_BIN]"
    echo "note: bun is the recommended runtime; falling back to node" >&2
  fi
fi

if [ -z "$RUNTIME_DESC" ]; then
  echo "error: no usable JavaScript runtime found." >&2
  echo "  The harness CLI requires Bun, or Node.js >= 22.6 (with type stripping)." >&2
  echo "  Install one of:" >&2
  echo "    - Bun:      https://bun.sh  (curl -fsSL https://bun.sh/install | bash)" >&2
  echo "    - Node 22.6+: https://nodejs.org" >&2
  exit 3
fi
echo "runtime:   $RUNTIME_DESC"

# --- 2. Native ReShade FX compiler ----------------------------------------
if [ "$SKIP_BUILD" -eq 1 ] && [ -x "$FXC_BIN" ]; then
  echo "native:    $FXC_BIN already built, skipping build (--skip-build)"
else
  echo "native:    building reshadefx (tools/native/reshade-fxc/build.sh) ..."
  BUILD_RC=0
  bash "$ROOT/tools/native/reshade-fxc/build.sh" || BUILD_RC=$?
  if [ "$BUILD_RC" -ne 0 ]; then
    echo "error: native compiler build failed (exit $BUILD_RC)." >&2
    echo "  A C++20 compiler is required (g++ >= 11, clang++ >= 14, or MSVC)." >&2
    echo "  See the build output above." >&2
    exit 3
  fi
fi
if [ ! -x "$FXC_BIN" ]; then
  echo "error: expected $FXC_BIN to exist after the build, but it does not." >&2
  exit 3
fi

# --- 3. Environment report -------------------------------------------------
echo
echo "== harness doctor =="
DOCTOR_RC=0
"$HARNESS" doctor --no-color || DOCTOR_RC=$?
if [ "$DOCTOR_RC" -ne 0 ]; then
  echo "error: harness doctor reported a problem (exit $DOCTOR_RC) — see above." >&2
  exit 3
fi

# --- 4. Self-test (must pass) ----------------------------------------------
echo
echo "== harness selftest =="
SELFTEST_RC=0
"$HARNESS" selftest --no-color || SELFTEST_RC=$?
if [ "$SELFTEST_RC" -ne 0 ]; then
  echo "error: harness selftest FAILED (exit $SELFTEST_RC) — the harness itself" >&2
  echo "  is not healthy on this machine; fix the failures above before running CI." >&2
  exit "$SELFTEST_RC"
fi

# --- 5. Summary ------------------------------------------------------------
echo
echo "=============================================="
echo " Environment ready — harness CI can run"
echo "=============================================="
echo " harness root:  $ROOT"
echo " runtime:       $RUNTIME_DESC"
echo " native fxc:    $FXC_BIN"
if [ -f "$ROOT/../../../Shaders" ] || [ -d "$ROOT/../../../Shaders" ]; then
  echo " shader tree:   $ROOT/../../../Shaders (real groups discoverable)"
else
  echo " shader tree:   $ROOT/../../../Shaders (not found — only fixture selftests will run)"
fi
echo " next steps:"
echo "   ci/run-local.sh            full validation sweep (all groups)"
echo "   ci/run-local.sh --quick    quick check (SweetFX, iMMERSE, qUINT)"
