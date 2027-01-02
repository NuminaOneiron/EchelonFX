#!/usr/bin/env bash
# Run complete, resource-chained AO/GI/Reflections/Dust smoke tests with Vulkan (lavapipe in CI).
# Kept as a dedicated workflow step so an unrelated family-audit failure in
# run-local.sh cannot prevent these targeted GPU diagnostics from executing.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_ROOT="$(cd "$HERE/.." && pwd)"
REPORT_DIR="$HARNESS_ROOT/reports"
VERIFIER="$HARNESS_ROOT/scripts/verify-gpu-chain.py"
PYTHON_BIN="$(command -v python3 || command -v python || true)"
GPU_MODE="${RGPU_CHAIN_GPU:-software}"
REPEAT="${RGPU_CHAIN_REPEAT:-1}"
IMPLEMENTATION_SWEEP="${RGPU_CHAIN_IMPLEMENTATION_SWEEP:-0}"
RAY_TRACING_SWEEP="${RGPU_CHAIN_RAYTRACING_SWEEP:-0}"
WIDTH="${RGPU_CHAIN_WIDTH:-320}"
HEIGHT="${RGPU_CHAIN_HEIGHT:-180}"
FRAMES="${RGPU_CHAIN_FRAMES:-1}"
REQUIRE_VENDOR="${RGPU_CHAIN_REQUIRE_VENDOR:-}"
DEVICE_INDEX="${RGPU_CHAIN_DEVICE_INDEX:-}"
GPU_ARGS=(--gpu "$GPU_MODE")

# Pin native validation to the physical device selected by the Windows runner.
if [[ -n "$REQUIRE_VENDOR" ]]; then
  case "$REQUIRE_VENDOR" in
    nvidia|amd|nvidia,amd|amd,nvidia) ;;
    *)
      echo "error: RGPU_CHAIN_REQUIRE_VENDOR must be nvidia, amd, or nvidia,amd." >&2
      exit 2
      ;;
  esac
  GPU_ARGS+=(--require-vendor "$REQUIRE_VENDOR")
fi
if [[ -n "$DEVICE_INDEX" ]]; then
  if [[ ! "$DEVICE_INDEX" =~ ^[0-9]+$ ]]; then
    echo "error: RGPU_CHAIN_DEVICE_INDEX must be a non-negative integer." >&2
    exit 2
  fi
  GPU_ARGS+=(--device "$DEVICE_INDEX")
fi

if [[ "$IMPLEMENTATION_SWEEP" != "0" && "$IMPLEMENTATION_SWEEP" != "1" ]]; then
  echo "error: RGPU_CHAIN_IMPLEMENTATION_SWEEP must be '0' or '1'." >&2
  exit 2
fi
if [[ "$RAY_TRACING_SWEEP" != "0" && "$RAY_TRACING_SWEEP" != "1" ]]; then
  echo "error: RGPU_CHAIN_RAYTRACING_SWEEP must be '0' or '1'." >&2
  exit 2
fi
if [[ "$GPU_MODE" != "software" && "$GPU_MODE" != "native" ]]; then
  echo "error: RGPU_CHAIN_GPU must be 'software' or 'native'." >&2
  exit 2
fi
if [[ ! "$REPEAT" =~ ^[1-9][0-9]*$ ]] || (( REPEAT > 100 )); then
  echo "error: RGPU_CHAIN_REPEAT must be an integer from 1 through 100." >&2
  exit 2
fi
if [[ ! "$WIDTH" =~ ^[0-9]+$ ]] || [[ ! "$HEIGHT" =~ ^[0-9]+$ ]] \
    || (( WIDTH < 64 || WIDTH > 8192 || HEIGHT < 64 || HEIGHT > 8192 || WIDTH * HEIGHT > 33177600 )); then
  echo "error: RGPU_CHAIN_WIDTH/HEIGHT must be 64..8192 and total at most 33,177,600 pixels." >&2
  exit 2
fi
if [[ ! "$FRAMES" =~ ^[1-9][0-9]*$ ]] || (( FRAMES > 256 )); then
  echo "error: RGPU_CHAIN_FRAMES must be an integer from 1 through 256." >&2
  exit 2
fi

if [[ -z "$PYTHON_BIN" ]]; then
  echo "error: Python 3 is required for Vulkan chain report verification." >&2
  exit 1
fi
if ! command -v bun >/dev/null 2>&1; then
  echo "error: Bun is required to run runtime-gpu.ts in this CI job." >&2
  exit 1
fi

mkdir -p "$REPORT_DIR"

failures=0
echo "== Vulkan executor and chain report self-tests =="
if ! bun "$HARNESS_ROOT/scripts/runtime-gpu.ts" --self-test; then
  echo "error: runtime-gpu executor self-test failed." >&2
  failures=$((failures + 1))
fi
if ! "$PYTHON_BIN" "$VERIFIER" --self-test; then
  echo "error: GPU chain report verifier self-test failed." >&2
  failures=$((failures + 1))
fi

run_chain() {
  local effect="$1"
  local technique="$2"
  local expected_passes="$3"
  local report="$4"
  shift 4
  local -a uniform_args=("$@")
  local -a nonblack_passes=()
  local -a nonzero_passes=()
  case "$effect" in
    EchelonFX_AmbientOcclusion.fx)
      # Require a visible AO estimator and final composite. The contribution
      # layer can be below the perceptual black heuristic on synthetic depth,
      # so assert its finite non-zero delta separately.
      nonblack_passes+=(--require-nonblack-pass 8 --require-nonblack-pass 12)
      nonzero_passes+=(--require-nonzero-pass 9)
      uniform_args+=(
        --uniform "EFX_AO_DepthAvailable=true"
        --uniform "EFX_AO_Implementation=5"
        --uniform "EFX_AO_Quality=3"
        --uniform "EFX_AO_Resolution=0"
        --uniform "EFX_AO_Strength=2.0"
        --uniform "EFX_AO_Intensity=2.0"
        --uniform "EFX_AO_Radius=0.12"
        --uniform "EFX_AO_GTAORadiusFalloff=1.0"
        --uniform "EFX_AO_Shadows=true"
        --uniform "EFX_AO_ShadowStrength=1.0"
        --uniform "EFX_AO_ShadowDistance=0.2"
        --uniform "EFX_AO_ShadowDirectionX=1.0"
        --uniform "EFX_AO_ShadowDirectionY=0.0"
        --uniform "EFX_AO_Penumbra=0.0"
      )
      ;;
    EchelonFX_GlobalIllumination.fx)
      # pass 4 is the GI estimate; pass 6 is the current-frame composite layer.
      nonblack_passes+=(--require-nonblack-pass 4 --require-nonblack-pass 6)
      uniform_args+=(--uniform "EFX_SSGI_DepthAvailable=true")
      ;;
    EchelonFX_Reflections.fx)
      # pass 8 is the reflection estimate; pass 11 is its current-frame composite layer.
      nonblack_passes+=(--require-nonblack-pass 8 --require-nonblack-pass 11)
      uniform_args+=(--uniform "EFX_SSR_DepthAvailable=true")
      ;;
    EchelonFX_VolumetricFog.fx)
      nonblack_passes+=(--require-nonblack-pass 2)
      uniform_args+=(--uniform "EFX_Fog_DepthAvailable=true")
      ;;
    EchelonFX_VolumetricDust.fx)
      # Require both reduced haze estimators and the final composite to
      # produce visible output; check the current contribution layer for a
      # finite non-zero delta separately from the perceptual black heuristic.
      nonblack_passes+=(
        --require-nonblack-pass 0
        --require-nonblack-pass 1
        --require-nonblack-pass 4
      )
      nonzero_passes+=(--require-nonzero-pass 2)
      uniform_args+=(
        --uniform "EFX_Dust_DepthAvailable=true"
        --uniform "EFX_Dust_Implementation=0"
        --uniform "EFX_Dust_Quality=3"
        --uniform "EFX_Dust_Haze_Strength=1.0"
        --uniform "EFX_Dust_Haze_Density=2.0"
        --uniform "EFX_Dust_Haze_Extinction=2.0"
        --uniform "EFX_Dust_Haze_Humidity=1.0"
        --uniform "EFX_Dust_Haze_MaxDistance=128.0"
      )
      ;;
    EchelonFX_VirtualLights.fx)
      nonblack_passes+=(--require-nonblack-pass 4)
      uniform_args+=(
        --uniform "EFX_VL_DepthAvailable=true"
        --uniform "EFX_VL_Enable=true"
        --uniform "EFX_VL_Light1Enable=true"
        --uniform "EFX_VL_Light1Intensity=1.0"
        --uniform "EFX_VL_Light1Size=0.1"
      )
      ;;
    *) echo "error: no active-estimator pass is defined for $effect" >&2; return 2 ;;
  esac

  echo "-- $effect: full technique chain ($expected_passes passes; GPU=$GPU_MODE resolution=${WIDTH}x${HEIGHT} repeat=$REPEAT frames=$FRAMES)"
  if ! bun "$HARNESS_ROOT/scripts/runtime-gpu.ts" \
    --smoke --group EchelonFX --effect "$effect" \
    --gpu "$GPU_MODE" "${GPU_ARGS[@]}" --chain --timestamps --repeat "$REPEAT" \
    --width "$WIDTH" --height "$HEIGHT" --frames "$FRAMES" "${uniform_args[@]}" --json > "$report"; then
    echo "error: Vulkan chained execution failed for $effect" >&2
    return 1
  fi

  "$PYTHON_BIN" "$VERIFIER" "$report" \
    --effect "$effect" --technique "$technique" \
    --expected-passes "$expected_passes" \
    "${nonblack_passes[@]}" "${nonzero_passes[@]}"
}

# The run_chain helper enables each effect's hidden depth-ready source
# uniform, so its deterministic synthetic depth texture exercises the live
# AO, GI, reflection, Fog, Dust and Virtual Lights contribution paths.
# These single-effect runs intentionally leave the Framework publisher out
# of the chain. Each consumer must still render its current-frame contribution
# from Kernel fallback values; only the reservoir-valid alpha/history is gated
# on a live Framework publisher. The required non-black layer checks protect
# that Framework-off fallback as well as the primary estimator outputs.
run_chain \
  "EchelonFX_AmbientOcclusion.fx" "EchelonFX_AmbientOcclusion" 14 \
  "$REPORT_DIR/runtime-gpu-chain-ao.json" || failures=$((failures + 1))
run_chain \
  "EchelonFX_GlobalIllumination.fx" "EchelonFX_GlobalIllumination" 12 \
  "$REPORT_DIR/runtime-gpu-chain-gi.json" || failures=$((failures + 1))
run_chain \
  "EchelonFX_Reflections.fx" "EchelonFX_Reflections" 16 \
  "$REPORT_DIR/runtime-gpu-chain-reflections.json" || failures=$((failures + 1))
run_chain \
  "EchelonFX_VolumetricFog.fx" "EchelonFX_VolumetricFog" 7 \
  "$REPORT_DIR/runtime-gpu-chain-fog.json" || failures=$((failures + 1))
run_chain \
  "EchelonFX_VolumetricDust.fx" "EchelonFX_VolumetricDust" 7 \
  "$REPORT_DIR/runtime-gpu-chain-dust.json" || failures=$((failures + 1))
run_chain \
  "EchelonFX_VirtualLights.fx" "EchelonFX_VirtualLights" 8 \
  "$REPORT_DIR/runtime-gpu-chain-virtual-lights.json" || failures=$((failures + 1))

# Optional full primary-estimator selector sweep for local hardware profiling.
# The default CI path intentionally runs only the shipped presets above.
if [[ "$IMPLEMENTATION_SWEEP" == "1" ]]; then
  echo "== Primary estimator implementation sweep =="
  for selector in $(seq 0 9); do
    run_chain "EchelonFX_AmbientOcclusion.fx" "EchelonFX_AmbientOcclusion" 14 \
      "$REPORT_DIR/runtime-gpu-chain-ao-impl-$selector.json" \
      --uniform "EFX_AO_Implementation=$selector" \
      --uniform "EFX_AO_Quality=3" || failures=$((failures + 1))
  done
  for selector in $(seq 0 5); do
    run_chain "EchelonFX_GlobalIllumination.fx" "EchelonFX_GlobalIllumination" 12 \
      "$REPORT_DIR/runtime-gpu-chain-gi-impl-$selector.json" \
      --uniform "EFX_SSGI_Implementation=$selector" \
      --uniform "EFX_SSGI_Quality=3" || failures=$((failures + 1))
  done
  for selector in $(seq 0 5); do
    run_chain "EchelonFX_Reflections.fx" "EchelonFX_Reflections" 16 \
      "$REPORT_DIR/runtime-gpu-chain-reflections-impl-$selector.json" \
      --uniform "EFX_SSR_Implementation=$selector" \
      --uniform "EFX_SSR_Quality=3" || failures=$((failures + 1))
  done
  for selector in 0 1 2; do
    run_chain "EchelonFX_VolumetricDust.fx" "EchelonFX_VolumetricDust" 7 \
      "$REPORT_DIR/runtime-gpu-chain-dust-impl-$selector.json" \
      --uniform "EFX_Dust_Implementation=$selector" \
      --uniform "EFX_Dust_Quality=3" || failures=$((failures + 1))
  done
fi

# Ray-traced estimator sweep. The local OverrideRT uniform is the actual enable
# for these paths; Dust also needs non-zero path-traced lighting strength.
if [[ "$RAY_TRACING_SWEEP" == "1" ]]; then
  echo "== Ray-traced estimator implementation sweep (Ultra quality) =="
  for selector in $(seq 0 6); do
    run_chain "EchelonFX_AmbientOcclusion.fx" "EchelonFX_AmbientOcclusion" 14 \
      "$REPORT_DIR/runtime-gpu-chain-ao-rt-$selector.json" \
      --uniform "EFX_AO_OverrideRT=true" \
      --uniform "EFX_AO_RTImplementation=$selector" \
      --uniform "EFX_AO_Quality=3" || failures=$((failures + 1))
  done
  for selector in $(seq 0 3); do
    run_chain "EchelonFX_GlobalIllumination.fx" "EchelonFX_GlobalIllumination" 12 \
      "$REPORT_DIR/runtime-gpu-chain-gi-rt-$selector.json" \
      --uniform "EFX_SSGI_OverrideRT=true" \
      --uniform "EFX_SSGI_RTImplementation=$selector" \
      --uniform "EFX_SSGI_Quality=3" || failures=$((failures + 1))
  done
  for selector in $(seq 0 4); do
    run_chain "EchelonFX_VolumetricDust.fx" "EchelonFX_VolumetricDust" 7 \
      "$REPORT_DIR/runtime-gpu-chain-dust-rt-$selector.json" \
      --uniform "EFX_Dust_Implementation=2" \
      --uniform "EFX_Dust_OverrideRT=true" \
      --uniform "EFX_Dust_RTImplementation=$selector" \
      --uniform "EFX_Dust_RTLightingStrength=1.0" \
      --uniform "EFX_Dust_Quality=3" || failures=$((failures + 1))
  done
fi

if [[ "$failures" -ne 0 ]]; then
  echo "error: $failures targeted EchelonFX Vulkan chain test(s) failed." >&2
  exit 1
fi

echo "All targeted EchelonFX Vulkan technique chains passed."
