#!/usr/bin/env bash
# Local CI run for the ReShade shader test harness (Linux / macOS; Windows
# uses ci/run-local.ps1).
#
# What it does:
#   1. Prepares the environment (scripts/setup.sh: runtime check, native
#      compiler build, doctor, selftest) unless --skip-setup is given.
#   2. Validates REAL shader groups from ../../../../Shaders (relative to the Harness
#      root) with `harness validate` — every group listed by `harness list`
#      (or just SweetFX / iMMERSE / qUINT with --quick).
#   3. Compares the results against ci/known-baseline.json:
#        - a group failing that is NOT in knownFailingGroups  -> CI FAILURE
#        - a group in knownFailingGroups now passing          -> info note
#          (update the baseline), not a failure
#        - an expectedPassingGroups entry missing from the
#          shader tree                                        -> CI FAILURE
#   4. Prints a summary table and exits 0 iff the selftest passed and there
#      were no unexpected failures.
#
# Usage:
#   ci/run-local.sh                 full sweep (all groups)
#   ci/run-local.sh --quick         SweetFX + iMMERSE + qUINT (+ selftest)
#   ci/run-local.sh --skip-setup    skip scripts/setup.sh (environment must
#                                   already be prepared; used by the GitHub
#                                   Actions workflow, which runs selftest and
#                                   doctor as explicit steps)
#
# Exit codes: 0 = CI pass (selftest + no regressions vs baseline),
#             1 = failures/regressions or environment error,
#             2 = usage error.
#
# Works when invoked from any directory: all paths are resolved relative to
# this script's location. Uses the harness `--json` output mode for
# machine-readable per-group results.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
HARNESS="$ROOT/tools/harness/bin/harness"
SHADERS_ROOT="$ROOT/../../../../../Shaders"
BASELINE_FILE="$HERE/known-baseline.json"
CI_LOG_DIR="$ROOT/artifacts/ci"

QUICK=0
SKIP_SETUP=0
for arg in "$@"; do
  case "$arg" in
    --quick) QUICK=1 ;;
    --skip-setup) SKIP_SETUP=1 ;;
    -h|--help) sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)
      echo "error: unknown argument '$arg'" >&2
      echo "usage: ci/run-local.sh [--quick] [--skip-setup]" >&2
      exit 2
      ;;
  esac
done

# ---------------------------------------------------------------------------
# 1. Environment setup (runtime + native compiler + doctor + selftest)
# ---------------------------------------------------------------------------
SETUP_ARGS=""
if [ -x "$ROOT/tools/bin/reshade-fxc" ]; then
  SETUP_ARGS="--skip-build"
fi
if [ "$SKIP_SETUP" -eq 0 ]; then
  echo "== environment setup (scripts/setup.sh $SETUP_ARGS) =="
  SETUP_RC=0
  bash "$ROOT/scripts/setup.sh" $SETUP_ARGS || SETUP_RC=$?
  if [ "$SETUP_RC" -ne 0 ]; then
    echo "error: environment setup failed (exit $SETUP_RC) — aborting CI run." >&2
    exit "$SETUP_RC"
  fi
  echo
else
  if [ ! -x "$ROOT/tools/bin/reshade-fxc" ]; then
    echo "error: --skip-setup given but $ROOT/tools/bin/reshade-fxc is missing." >&2
    echo "  Run scripts/setup.sh first (or drop --skip-setup)." >&2
    exit 1
  fi
fi

if [ ! -d "$SHADERS_ROOT" ]; then
  echo "error: $SHADERS_ROOT not found — refusing to report a passing source validation." >&2
  echo "  Restore the EchelonFX Shaders tree and rerun the local validation." >&2
  exit 1
fi

# EchelonFX-specific source/manifest and declared-resource checks. These use
# Python's standard library only and run in both quick and full CI modes.
PYTHON_BIN="$(command -v python3 || command -v python || true)"
if [ -z "$PYTHON_BIN" ]; then
  echo "error: Python 3 is required for EchelonFX source/resource validation." >&2
  exit 1
fi
echo "== EchelonFX catalog tool (standalone, no dependencies) =="
# Resolve the tool the way the harness does: a binary that reports the source
# tool version declared in effect-catalog.json, from the gitignored
# per-platform directory first and then the tracked tools/bin copy. When
# neither reports that version, build it into the per-platform directory; the
# tracked copy is never overwritten, so a stale checkout stays clean.
_harness_platform_id() {
  local os_name arch
  os_name="$(uname -s | tr '[:upper:]' '[:lower:]')"
  case "$(uname -m)" in
    x86_64|amd64) arch="x64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) arch="$(uname -m | tr '[:upper:]' '[:lower:]')" ;;
  esac
  printf '%s-%s' "$os_name" "$arch"
}
PLATFORM_BIN_DIR="$ROOT/tools/bin/$(_harness_platform_id)"
EXPECTED_CATALOG_VERSION="$("$PYTHON_BIN" -c 'import json,sys; print(json.load(open(sys.argv[1]))["catalogTool"]["toolVersion"])' "$ROOT/../../../../../Shaders/EchelonFX/effect-catalog.json")"
# A binary older than its source is stale even when it reports the expected
# version: a same-version source edit keeps the version but changes the output
# (stale binaries re-encoding tracked textures is how tracked assets churn).
CATALOG_SOURCE="$ROOT/tools/native/efx_catalog/efx_catalog.c"
reports_catalog_version() { [ -x "$1" ] && [ "$("$1" --version 2>/dev/null)" = "efx_catalog $EXPECTED_CATALOG_VERSION" ]; }
usable_catalog_tool() { reports_catalog_version "$1" && [ ! "$CATALOG_SOURCE" -nt "$1" ]; }
CATALOG_TOOL=""
for _candidate in "$PLATFORM_BIN_DIR/efx_catalog" "$ROOT/tools/bin/efx_catalog"; do
  if usable_catalog_tool "$_candidate"; then CATALOG_TOOL="$_candidate"; break; fi
done
if [ -z "$CATALOG_TOOL" ]; then
  mkdir -p "$PLATFORM_BIN_DIR"
  for _CC in cc gcc clang; do
    if command -v "$_CC" >/dev/null 2>&1; then
      "$_CC" -std=c99 -O2 -D_DEFAULT_SOURCE -Wno-format-truncation -o "$PLATFORM_BIN_DIR/efx_catalog" "$ROOT/tools/native/efx_catalog/efx_catalog.c" && break
    fi
  done
  if reports_catalog_version "$PLATFORM_BIN_DIR/efx_catalog"; then
    CATALOG_TOOL="$PLATFORM_BIN_DIR/efx_catalog"
    echo "built efx_catalog $EXPECTED_CATALOG_VERSION -> $CATALOG_TOOL"
  else
    echo "error: could not build the efx_catalog tool (no C compiler found or wrong version)." >&2
    exit 1
  fi
fi
"$CATALOG_TOOL" --root "$ROOT/../../../.." --self-test
# --root takes the CODEBASE root (the directory holding Shaders/ and
# Textures/), i.e. the parent of the Harness tree - the former "$ROOT" pointed
# the check at the Harness dir itself, where ./Textures/EchelonFX/LensDirt
# does not exist, so local CI died silently (set -e) right after the
# self-test. The tool's own exe-derived default root resolves the same
# codebase root and needs no explicit override at all.
"$CATALOG_TOOL" --root "$ROOT/../../../.." --check

echo "== EchelonFX source-contract and resource-budget validation =="
"$PYTHON_BIN" "$ROOT/scripts/audit-echelonfx-ui.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/audit-echelonfx-ui.py" --root "$ROOT/../../../.."
# Full source-contract mode FIRST (the full check set pinning Shaders/EchelonFX
# against effect-catalog.json - the mode that catches source/catalog drift;
# the per-run check counts are printed by each invocation), then the
# self-test (the validator re-validates the live tree the same way).
# Both Python tools resolve the codebase root from their own script location
# when no explicit root is passed (the same convention as the catalog tool's
# exe-derived root), so these invocations are cwd-independent; the explicit
# root is passed anyway for parity and self-documentation.
CODEBASE_ROOT="$ROOT/../../../.."
echo "== Lighting family controls, implementation and resource audit =="
"$PYTHON_BIN" "$ROOT/scripts/audit-lighting-family.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/audit-lighting-family.py" --root "$CODEBASE_ROOT"
echo "== Cinematic family controls, override-scope and resource audit =="
"$PYTHON_BIN" "$ROOT/scripts/audit-cinematic-family.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/audit-cinematic-family.py" --root "$CODEBASE_ROOT"
"$PYTHON_BIN" "$ROOT/scripts/generate-echelonfx-dust-mote-atlas.py" --check --root "$CODEBASE_ROOT"
echo "== Color family controls, implementation, override-scope and resource audit =="
"$PYTHON_BIN" "$ROOT/scripts/audit-color-family.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/audit-color-family.py" --root "$CODEBASE_ROOT"
echo "== Detail family controls, quality, regional overrides and numerical contracts =="
"$PYTHON_BIN" "$ROOT/scripts/audit-detail-family.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/audit-detail-family.py" --root "$CODEBASE_ROOT"
echo "== Reconstruction family controls, quality, resource and numerical contracts =="
"$PYTHON_BIN" "$ROOT/scripts/audit-reconstruction-family.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/audit-reconstruction-family.py" --root "$CODEBASE_ROOT"
echo "== EchelonFX eight-effect requirements audit =="
"$PYTHON_BIN" "$ROOT/scripts/audit-effects-requirements.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/audit-effects-requirements.py" --root "$CODEBASE_ROOT"
"$PYTHON_BIN" "$ROOT/scripts/echelonfx_validate.py" --root "$CODEBASE_ROOT"
"$PYTHON_BIN" "$ROOT/scripts/echelonfx_validate.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/echelonfx_resource_audit.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/echelonfx_resource_audit.py" --root "$CODEBASE_ROOT" --width 640 --height 480 --check
"$PYTHON_BIN" "$ROOT/scripts/echelonfx_resource_audit.py" --root "$CODEBASE_ROOT" --width 1280 --height 720 --check
"$PYTHON_BIN" "$ROOT/scripts/echelonfx_resource_audit.py" --root "$CODEBASE_ROOT" --width 1920 --height 1080 --check
"$PYTHON_BIN" "$ROOT/scripts/echelonfx_resource_audit.py" --root "$CODEBASE_ROOT" --width 2560 --height 1440 --check
"$PYTHON_BIN" "$ROOT/scripts/echelonfx_resource_audit.py" --root "$CODEBASE_ROOT" --width 3840 --height 2160 --check
"$PYTHON_BIN" "$ROOT/scripts/echelonfx_resource_audit.py" --root "$CODEBASE_ROOT" --width 7681 --height 4321 --check
echo "== Runtime warning-class audit (offline reproduction of the user's fxc runtime log) =="
"$PYTHON_BIN" "$ROOT/scripts/audit-runtime-warning-classes.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/audit-runtime-warning-classes.py"
echo "== Fall-off-end (real X4000) lint: every non-void function returns on all paths =="
"$PYTHON_BIN" "$ROOT/scripts/audit-uninit-return.py" --self-test
"$PYTHON_BIN" "$ROOT/scripts/audit-uninit-return.py"
echo

# ---------------------------------------------------------------------------
# 2. Locate a JS runtime (needed to parse ci/known-baseline.json portably)
# ---------------------------------------------------------------------------
BUN_BIN=""
NODE_BIN=""
JS_RUNNER_ARGS=()
if command -v bun >/dev/null 2>&1; then
  BUN_BIN="$(command -v bun)"
elif command -v node >/dev/null 2>&1; then
  NODE_VERSION="$(node -p 'process.versions.node' 2>/dev/null || echo 0.0.0)"
  IFS=. read -r NODE_MAJOR NODE_MINOR _ <<< "$NODE_VERSION"
  NODE_MAJOR=${NODE_MAJOR:-0}
  NODE_MINOR=${NODE_MINOR:-0}
  if [ "$NODE_MAJOR" -gt 22 ] || { [ "$NODE_MAJOR" -eq 22 ] && [ "$NODE_MINOR" -ge 6 ]; }; then
    NODE_BIN="$(command -v node)"
    # Node 22.6–22.17 and 23.0–23.5 require the opt-in TS-strip flag.
    if { [ "$NODE_MAJOR" -eq 22 ] && [ "$NODE_MINOR" -lt 18 ]; } || { [ "$NODE_MAJOR" -eq 23 ] && [ "$NODE_MINOR" -lt 6 ]; }; then
      JS_RUNNER_ARGS=(--experimental-strip-types)
    fi
  fi
fi
if [ -z "$BUN_BIN" ] && [ -z "$NODE_BIN" ]; then
  echo "error: bun or node >= 22.6 is required to run the TypeScript tools." >&2
  exit 1
fi
js_eval() {
  if [ -n "$BUN_BIN" ]; then "$BUN_BIN" -e "$1"; else "$NODE_BIN" -e "$1"; fi
}
# Direct runner for the TypeScript tree gates; Node's TS-strip mode is
# selected by minor version just like tools/harness/bin/harness.
if [ -n "$BUN_BIN" ]; then JS_RUNNER="$BUN_BIN"; else JS_RUNNER="$NODE_BIN"; fi

# ---------------------------------------------------------------------------
# 3. Load the recorded baseline (ci/known-baseline.json)
# ---------------------------------------------------------------------------
if [ ! -f "$BASELINE_FILE" ]; then
  echo "error: baseline file not found: $BASELINE_FILE" >&2
  echo "  CI compares validation results against this file; it must exist." >&2
  exit 1
fi
BASELINE_PATH="$BASELINE_FILE"
export BASELINE_PATH
BASELINE_DUMP="$(js_eval '
const b = JSON.parse(require("fs").readFileSync(process.env.BASELINE_PATH, "utf8"));
for (const [name, reason] of Object.entries(b.knownFailingGroups || {})) console.log("F\t" + name + "\t" + reason);
for (const name of (b.expectedPassingGroups || [])) console.log("P\t" + name);
' </dev/null)"
unset BASELINE_PATH

BASELINE_FAIL_NAMES=()
BASELINE_FAIL_REASONS=()
BASELINE_PASS=()
TAB="$(printf '\t')"
while IFS="$TAB" read -r tag name reason; do
  if [ "$tag" = "F" ]; then
    BASELINE_FAIL_NAMES+=("$name")
    BASELINE_FAIL_REASONS+=("$reason")
  elif [ "$tag" = "P" ]; then
    BASELINE_PASS+=("$name")
  fi
done <<< "$BASELINE_DUMP"

known_fail_reason() {
  # Prints the recorded reason when $1 is a known-failing group; returns 1
  # (printing nothing) otherwise.
  local i
  for i in "${!BASELINE_FAIL_NAMES[@]}"; do
    if [ "${BASELINE_FAIL_NAMES[$i]}" = "$1" ]; then
      printf '%s\n' "${BASELINE_FAIL_REASONS[$i]}"
      return 0
    fi
  done
  return 1
}

# ---------------------------------------------------------------------------
# 4. Discover the real shader groups (`harness list`)
# ---------------------------------------------------------------------------
LIST_OUT="$("$HARNESS" list --no-color 2>&1)"
DISCOVERED=()
while IFS= read -r line; do
  name="$(printf '%s\n' "$line" | sed -n 's/^  \(.*\) — [0-9][0-9]* effect file(s).*/\1/p')"
  if [ -n "$name" ]; then
    DISCOVERED+=("$name")
  fi
done <<< "$LIST_OUT"

if [ "${#DISCOVERED[@]}" -eq 0 ]; then
  echo "error: harness list discovered 0 groups under $SHADERS_ROOT" >&2
  printf '%s\n' "$LIST_OUT" | head -20 >&2
  exit 1
fi

QUICK_GROUP_NAMES="SweetFX iMMERSE qUINT"
SWEEP_GROUPS=()
if [ "$QUICK" -eq 1 ]; then
  echo "== quick mode: validating $QUICK_GROUP_NAMES (selftest already ran in setup) =="
  for qg in $QUICK_GROUP_NAMES; do
    found=0
    for d in "${DISCOVERED[@]}"; do
      if [ "$d" = "$qg" ]; then found=1; break; fi
    done
    if [ "$found" -eq 0 ]; then
      echo "error: quick-mode group '$qg' not found in $SHADERS_ROOT" >&2
      exit 1
    fi
    SWEEP_GROUPS+=("$qg")
  done
else
  SWEEP_GROUPS=("${DISCOVERED[@]}")
  echo "== full sweep: validating all ${#SWEEP_GROUPS[@]} groups under $SHADERS_ROOT =="
fi

# ---------------------------------------------------------------------------
# 5. Codebase-wide cross-effect texture collision check (before the sweep)
# ---------------------------------------------------------------------------
# Per-group validation cannot see same-name texture conflicts ACROSS effects
# (the ReShade runtime merges same-named textures between every loaded
# effect); this gate simulates that merge over all 248 effects at once.
# The CI log directory must exist before this writes the collision log
# (regression fix: the mkdir previously lived in step 6, so a fresh checkout
# failed here with "No such file or directory" instead of a real verdict).
mkdir -p "$CI_LOG_DIR"
echo "== cross-effect texture collision check (harness check-collisions) =="
COLLISION_LOG="$CI_LOG_DIR/check-collisions.log"
if "$HARNESS" check-collisions --no-color >"$COLLISION_LOG" 2>&1; then
  tail -n 2 "$COLLISION_LOG"
else
  echo "error: cross-effect texture collisions detected (see $COLLISION_LOG):" >&2
  grep -E "^error:|^\[SEM-TEX" "$COLLISION_LOG" | head -20 >&2
  echo "CI FAILURE — fix the conflicting texture declarations." >&2
  exit 1
fi
echo

# ---------------------------------------------------------------------------
# 6. Sweep: `harness validate` every group (logs under artifacts/ci/)
# ---------------------------------------------------------------------------
TOTAL="${#SWEEP_GROUPS[@]}"
IDX=0
PASS_COUNT=0
FAIL_KNOWN=0
FAIL_UNEXPECTED=0
ERROR_COUNT=0
RESULT_NAME=()
RESULT_STATUS=()   # pass | fail-known | fail-new | error
RESULT_DETAIL=()
SWEEP_START=$SECONDS

for g in "${SWEEP_GROUPS[@]}"; do
  IDX=$((IDX + 1))
  printf '[%d/%d] %-22s ' "$IDX" "$TOTAL" "$g"
  GROUP_START=$SECONDS
  OUT=""
  RC=0
  OUT="$("$HARNESS" validate "$g" --no-color --json 2>&1)" || RC=$?
  DURATION=$((SECONDS - GROUP_START))
  LOG_FILE="$CI_LOG_DIR/${g//\//_}.log"
  printf '%s\n' "$OUT" > "$LOG_FILE"

  # Machine-readable verdict from the --json trailer: {"exitCode":N,...,
  # "overall":"pass"|"fail"}; the process exit code carries the same verdict.
  OVERALL="$(printf '%s\n' "$OUT" | sed -n 's/.*"overall": *"\([^"]*\)".*/\1/p' | tail -n 1)"
  if [ -z "$OVERALL" ]; then OVERALL="error"; fi

  RESULT_NAME+=("$g")
  if [ "$RC" -eq 0 ]; then
    PASS_COUNT=$((PASS_COUNT + 1))
    RESULT_STATUS+=("pass")
    RESULT_DETAIL+=("PASS")
    printf 'PASS [%ds]\n' "$DURATION"
  elif [ "$RC" -eq 1 ]; then
    REASON="$(known_fail_reason "$g" || true)"
    if [ -n "$REASON" ]; then
      FAIL_KNOWN=$((FAIL_KNOWN + 1))
      RESULT_STATUS+=("fail-known")
      RESULT_DETAIL+=("FAIL (known: $REASON)")
      printf 'FAIL — known issue [%ds]\n' "$DURATION"
    else
      FAIL_UNEXPECTED=$((FAIL_UNEXPECTED + 1))
      RESULT_STATUS+=("fail-new")
      RESULT_DETAIL+=("FAIL (UNEXPECTED — not in ci/known-baseline.json)")
      printf 'FAIL — UNEXPECTED [%ds]\n' "$DURATION"
    fi
  else
    ERROR_COUNT=$((ERROR_COUNT + 1))
    RESULT_STATUS+=("error")
    RESULT_DETAIL+=("ERROR (harness exit $RC)")
    printf 'ERROR (harness exit %d, overall=%s) [%ds]\n' "$RC" "$OVERALL" "$DURATION"
  fi

  # Surface details immediately for anything that is not an expected result.
  if [ "${RESULT_STATUS[$((IDX - 1))]}" != "pass" ] && [ "${RESULT_STATUS[$((IDX - 1))]}" != "fail-known" ]; then
    printf '%s\n' "$OUT" | tail -n 30 | sed 's/^/    | /'
    printf '    | (full log: %s)\n' "$LOG_FILE"
  fi
done
SWEEP_SECS=$((SECONDS - SWEEP_START))

# ---------------------------------------------------------------------------
# 7. Baseline comparison
# ---------------------------------------------------------------------------
MISSING_EXPECTED=0
NOTES=()

# Known-failing groups that now pass: informational, ask for a baseline update.
for i in "${!BASELINE_FAIL_NAMES[@]}"; do
  g="${BASELINE_FAIL_NAMES[$i]}"
  reason="${BASELINE_FAIL_REASONS[$i]}"
  for j in "${!RESULT_NAME[@]}"; do
    if [ "${RESULT_NAME[$j]}" = "$g" ] && [ "${RESULT_STATUS[$j]}" = "pass" ]; then
      NOTES+=("'$g' is recorded as known-failing (\"$reason\") but now PASSES — update ci/known-baseline.json (move it to expectedPassingGroups).")
    fi
  done
done

# Expected-passing groups absent from the shader tree count as regressions
# (they cannot pass if they are not there). Skipped in quick mode: --quick
# only sweeps three groups, so absence says nothing about the tree.
if [ "$QUICK" -eq 0 ]; then
  for g in "${BASELINE_PASS[@]}"; do
    found=0
    for d in "${DISCOVERED[@]}"; do
      if [ "$d" = "$g" ]; then found=1; break; fi
    done
    if [ "$found" -eq 0 ]; then
      MISSING_EXPECTED=$((MISSING_EXPECTED + 1))
      NOTES+=("REGRESSION: expected-passing group '$g' was not discovered in the shader tree (removed or renamed?).")
    fi
  done
fi

# ---------------------------------------------------------------------------
# 7b. Round-8 tree gates (deterministic, fast, read-only): provenance,
#     freshness, warning trend, uniform defaults, technique graph, array
#     bounds. Each tool carries its own written-declines allowlist; a NEW
#     finding fails CI.
# ---------------------------------------------------------------------------
echo "== round-8 tree gates (provenance/freshness/warnings/defaults/graph/bounds/cross-validate) =="
GATE_RC=0
PROVENANCE_MANIFEST="$ROOT/artifacts/provenance-manifest.json"
if [ -f "$PROVENANCE_MANIFEST" ]; then
  "$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/provenance-manifest.ts" || GATE_RC=1
else
  echo "note: no promoted-tree provenance manifest is present; verifying the manifest tool contract without treating an uninitialized baseline as shader drift."
  "$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/provenance-manifest.ts" --self-test || GATE_RC=1
fi
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/freshness-gate.ts"           || GATE_RC=1
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/warning-trend.ts"            || GATE_RC=1
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/uniform-defaults.ts"         || GATE_RC=1
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/technique-graph.ts"          || GATE_RC=1
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/array-bounds.ts"             || GATE_RC=1
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/backend-cross-validate.ts" --self-test || GATE_RC=1
echo "== source-audit deterministic self-tests (include hygiene / dead functions / duplicate code) =="
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/audit-include-hygiene.ts" --self-test || GATE_RC=1
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/audit-shader-dead-functions.ts" --self-test || GATE_RC=1
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/audit-duplicate-code.ts" --self-test || GATE_RC=1
echo "== EchelonFX source hygiene scans (read-only candidate reports) =="
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/audit-include-hygiene.ts" --group EchelonFX || GATE_RC=1
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/audit-shader-dead-functions.ts" --group EchelonFX || GATE_RC=1
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/audit-duplicate-code.ts" --group EchelonFX || GATE_RC=1
echo "== round-8 annotation widget audit (informational - the tool documents its declines and always exits 0; not a gate)"
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/audit-ui-annotations.ts"
echo "== round-9 GPU smoke gate (real lavapipe execution; capability-gated) =="
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/runtime-gpu.ts" --self-test || GATE_RC=1
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/runtime-gpu.ts" --smoke --ci || GATE_RC=1
echo "== Vulkan timestamp-query contract smoke (single-target Adaptive Lens pass) =="
TIMESTAMP_REPORT="$ROOT/reports/runtime-gpu-timestamp-smoke.json"
mkdir -p "$ROOT/reports"
if "$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/runtime-gpu.ts" \
  --smoke --ci --group EchelonFX --effect EchelonFX_AdaptiveLens.fx \
  --gpu software --timestamps --repeat 2 --json > "$TIMESTAMP_REPORT"; then
  if ! python3 - "$TIMESTAMP_REPORT" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as stream:
    report = json.load(stream)

profiling = report.get("profiling", {})
if profiling.get("deviceTimestampsRequested") is not True:
    raise SystemExit("timestamp smoke did not record that device timestamps were requested")

timed_passes = [
    item for item in report.get("verdicts", [])
    if isinstance(item.get("gpuTimingAvailable"), bool)
]
if not timed_passes:
    raise SystemExit("timestamp smoke produced no per-pass timing availability result")

for item in timed_passes:
    if item["gpuTimingAvailable"]:
        samples = item.get("gpuTimingsMs")
        if not isinstance(samples, list) or not samples or any(
            not isinstance(value, (int, float)) or value < 0 for value in samples
        ):
            raise SystemExit("timestamp smoke reported availability without valid device samples")

available = sum(item["gpuTimingAvailable"] for item in timed_passes)
print(
    f"Vulkan timestamp-query smoke: {len(timed_passes)} pass result(s), "
    f"{available} with device timestamps; unsupported queues are reported explicitly."
)
PY
  then
    GATE_RC=1
  fi
else
  GATE_RC=1
fi

echo "== round-10 GPU uniform-fuzz gate (deterministic min/max/crossed/random vectors + quantized goldens; capability-gated) =="
"$JS_RUNNER" "${JS_RUNNER_ARGS[@]}" "$ROOT/scripts/runtime-gpu.ts" --fuzz --ci || GATE_RC=1
if [ "$GATE_RC" -ne 0 ]; then
  echo "error: round-8/9 tree gate(s) failed." >&2
  FAIL_UNEXPECTED=$((FAIL_UNEXPECTED + 1))
fi
echo

# ---------------------------------------------------------------------------
# 8. Summary
# ---------------------------------------------------------------------------
{
  echo
  echo "======================== CI summary ========================"
  for j in "${!RESULT_NAME[@]}"; do
    printf '  %-24s %-11s %s\n' "${RESULT_NAME[$j]}" "${RESULT_STATUS[$j]}" "${RESULT_DETAIL[$j]}"
  done
  echo "============================================================"
  echo "  groups swept:      $TOTAL"
  echo "  passed:            $PASS_COUNT"
  echo "  failed (known):    $FAIL_KNOWN"
  echo "  failed (NEW):      $FAIL_UNEXPECTED"
  echo "  harness errors:    $ERROR_COUNT"
  if [ "$QUICK" -eq 0 ]; then
    echo "  missing expected:  $MISSING_EXPECTED"
  fi
  echo "  sweep time:        ${SWEEP_SECS}s"
  echo "  baseline:          $BASELINE_FILE (${#BASELINE_PASS[@]} expected passing, ${#BASELINE_FAIL_NAMES[@]} known failing)"
  if [ "${#NOTES[@]}" -gt 0 ]; then
    echo "  notes:"
    for n in "${NOTES[@]}"; do
      echo "    - $n"
    done
  fi
  echo "============================================================"
  if [ "$FAIL_UNEXPECTED" -gt 0 ] || [ "$ERROR_COUNT" -gt 0 ] || [ "$MISSING_EXPECTED" -gt 0 ]; then
    echo "  RESULT: FAIL — new failures or regressions detected (see above)."
  else
    echo "  RESULT: PASS — selftest passed and no new failures vs the baseline."
  fi
  echo "============================================================"
} | tee "$CI_LOG_DIR/summary.txt"

if [ "$FAIL_UNEXPECTED" -gt 0 ] || [ "$ERROR_COUNT" -gt 0 ] || [ "$MISSING_EXPECTED" -gt 0 ]; then
  exit 1
fi
exit 0
