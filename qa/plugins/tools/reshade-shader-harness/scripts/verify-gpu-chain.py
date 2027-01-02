#!/usr/bin/env python3
"""Validate a targeted, technique-chained Vulkan smoke report.

The runtime's exit code alone is not sufficient for this gate: the smoke runner
can report a successful process even when the selected executor path declines
a pass or cannot connect an upstream render target. This validator requires a
complete single-effect report, full expected pass coverage, actual upstream
resource bindings, no missing chain links, and well-formed timestamp metadata.
"""

from __future__ import annotations

import argparse
import json
import math
import statistics
import sys
from pathlib import Path
from typing import Any


FAIL_VERDICTS = {"FLAG_NAN", "EXEC_FAIL", "EXEC_TIMEOUT", "DECLINE", "SKIP"}


def validate_report(
    report: Any,
    effect_suffix: str,
    expected_technique: str,
    expected_passes: int,
    required_nonblack_passes: set[int] | None = None,
    required_nonzero_passes: set[int] | None = None,
) -> list[str]:
    errors: list[str] = []
    if not isinstance(report, dict):
        return ["report root must be a JSON object"]

    if report.get("resourceFlow") != "technique-chain (host readback/re-upload between pass processes)":
        errors.append("report did not confirm technique-chain resource flow")
    if report.get("effects") != 1:
        errors.append(f"expected exactly one selected effect, got {report.get('effects')!r}")

    profiling = report.get("profiling")
    if not isinstance(profiling, dict) or profiling.get("deviceTimestampsRequested") is not True:
        errors.append("Vulkan device timestamps were not requested")

    verdicts = report.get("verdicts")
    if not isinstance(verdicts, list):
        return errors + ["verdicts must be an array"]
    if len(verdicts) != expected_passes:
        errors.append(f"expected {expected_passes} pass verdicts, got {len(verdicts)}")

    prior_outputs: set[str] = set()
    chained_bind_count = 0
    produced_target_count = 0
    seen_passes: list[str] = []

    for index, item in enumerate(verdicts):
        label = f"pass[{index}]"
        if not isinstance(item, dict):
            errors.append(f"{label} must be an object")
            continue

        effect = item.get("effect")
        if not isinstance(effect, str) or not effect.endswith(effect_suffix):
            errors.append(f"{label} belongs to unexpected effect {effect!r}")

        if item.get("technique") != expected_technique:
            errors.append(f"{label} has unexpected technique {item.get('technique')!r}")

        pass_name = item.get("pass")
        seen_passes.append(pass_name if isinstance(pass_name, str) else "")
        if pass_name != f"pass{index}":
            errors.append(f"{label} expected sequential pass{index}, got {pass_name!r}")

        verdict = item.get("verdict")
        if verdict in FAIL_VERDICTS:
            errors.append(f"{label} verdict is {verdict}: {item.get('detail', '')}")
        elif verdict not in {"PASS", "FLAG_BLACK"}:
            errors.append(f"{label} has unknown or incomplete verdict {verdict!r}")
        if required_nonblack_passes and index in required_nonblack_passes and verdict != "PASS":
            errors.append(
                f"{label} is an active estimator pass and must produce non-black output; "
                f"got {verdict!r}"
            )
        if required_nonzero_passes and index in required_nonzero_passes:
            mean = item.get("mean")
            measurable_signal = (
                isinstance(mean, list)
                and any(
                    isinstance(value, (int, float))
                    and not isinstance(value, bool)
                    and math.isfinite(value)
                    and abs(value) >= 1.0e-6
                    for value in mean
                )
            )
            if not measurable_signal:
                errors.append(
                    f"{label} is a required current-frame contribution pass and must "
                    "contain a finite mean signal of at least 1e-6 in one channel"
                )

        # New executor telemetry is mandatory for chain-mode reports. It lets
        # this gate distinguish a real pass-to-pass binding from a zero-filled
        # fallback that would otherwise still produce a syntactically valid run.
        for key in ("chainedInputs", "missingChainedInputs", "producedTargets"):
            if not isinstance(item.get(key), list) or any(
                not isinstance(value, str) or not value for value in item.get(key, [])
            ):
                errors.append(f"{label} is missing a valid {key} array")

        chained_inputs = item.get("chainedInputs", [])
        missing_inputs = item.get("missingChainedInputs", [])
        outputs = item.get("producedTargets", [])

        if isinstance(chained_inputs, list):
            chained_bind_count += len(chained_inputs)
            unavailable = sorted(set(chained_inputs) - prior_outputs)
            if unavailable:
                errors.append(f"{label} binds inputs not published by earlier passes: {unavailable}")
        if isinstance(missing_inputs, list) and missing_inputs:
            errors.append(f"{label} has missing upstream render-target bindings: {sorted(set(missing_inputs))}")
        if isinstance(outputs, list):
            produced_target_count += len(outputs)
            prior_outputs.update(outputs)

        host_samples = item.get("timingsMs")
        if not isinstance(host_samples, list) or not host_samples or any(
            not isinstance(sample, (int, float))
            or not math.isfinite(sample)
            or sample < 0
            for sample in host_samples
        ):
            errors.append(f"{label} lacks valid host-process timing samples")

        timing_available = item.get("gpuTimingAvailable")
        timing_samples = item.get("gpuTimingsMs")
        if not isinstance(timing_available, bool):
            errors.append(f"{label} lacks a boolean gpuTimingAvailable result")
        elif timing_available:
            if not isinstance(timing_samples, list) or not timing_samples:
                errors.append(f"{label} reports GPU timing available without samples")
            elif any(
                not isinstance(sample, (int, float))
                or not math.isfinite(sample)
                or sample < 0
                for sample in timing_samples
            ):
                errors.append(f"{label} contains an invalid GPU timestamp sample")
        elif timing_samples not in (None, []):
            errors.append(f"{label} reports timestamp samples while timing is unavailable")

    expected_sequence = [f"pass{i}" for i in range(expected_passes)]
    if seen_passes != expected_sequence:
        errors.append("pass sequence is incomplete or out of technique order")
    if chained_bind_count == 0:
        errors.append("no earlier-pass render target was actually bound by a later pass")
    if produced_target_count == 0:
        errors.append("no named render target was captured for downstream passes")

    return errors


def self_test() -> int:
    fixture = {
        "resourceFlow": "technique-chain (host readback/re-upload between pass processes)",
        "effects": 1,
        "profiling": {"deviceTimestampsRequested": True},
        "verdicts": [
            {
                "effect": "EchelonFX/Lighting/EchelonFX_AmbientOcclusion.fx",
                "technique": "EchelonFX_AmbientOcclusion",
                "pass": "pass0",
                "verdict": "PASS",
                "detail": "synthetic",
                "chainedInputs": [],
                "missingChainedInputs": [],
                "producedTargets": ["Mip0", "Normals"],
                "timingsMs": [0.40],
                "gpuTimingAvailable": True,
                "gpuTimingsMs": [0.25],
            },
            {
                "effect": "EchelonFX/Lighting/EchelonFX_AmbientOcclusion.fx",
                "technique": "EchelonFX_AmbientOcclusion",
                "pass": "pass1",
                "verdict": "FLAG_BLACK",
                "detail": "Framework-only reservoir scratch; black is expected without the Framework publisher",
                "mean": [2.0e-6, 0.0, 0.0, 0.0],
                "chainedInputs": ["Mip0"],
                "missingChainedInputs": [],
                "producedTargets": ["Mip1"],
                "timingsMs": [0.55],
                "gpuTimingAvailable": False,
                "gpuTimingsMs": [],
            },
        ],
    }
    # The first pass is a required visible estimate; the second is a
    # Framework-only scratch pass that must remain valid when black.
    errors = validate_report(
        fixture,
        "EchelonFX_AmbientOcclusion.fx",
        "EchelonFX_AmbientOcclusion",
        2,
        required_nonblack_passes={0},
        required_nonzero_passes={1},
    )
    if errors:
        print("self-test FAIL: non-black estimate and small non-zero current contribution were rejected: " + "; ".join(errors))
        return 1

    broken = json.loads(json.dumps(fixture))
    broken["verdicts"][1]["missingChainedInputs"] = ["Mip0"]
    broken["verdicts"][1]["chainedInputs"] = []
    errors = validate_report(broken, "EchelonFX_AmbientOcclusion.fx", "EchelonFX_AmbientOcclusion", 2)
    if not any("missing upstream" in error for error in errors):
        print("self-test FAIL: missing upstream binding was not rejected")
        return 1

    no_chain = json.loads(json.dumps(fixture))
    no_chain["verdicts"][1]["chainedInputs"] = ["NotPublished"]
    errors = validate_report(no_chain, "EchelonFX_AmbientOcclusion.fx", "EchelonFX_AmbientOcclusion", 2)
    if not any("not published" in error for error in errors):
        print("self-test FAIL: unproduced texture binding was not rejected")
        return 1

    errors = validate_report(
        fixture,
        "EchelonFX_AmbientOcclusion.fx",
        "EchelonFX_AmbientOcclusion",
        2,
        required_nonblack_passes={1},
    )
    if not any("must produce non-black output" in error for error in errors):
        print("self-test FAIL: configured estimator pass accepted an all-black output")
        return 1

    small_signal_missing = json.loads(json.dumps(fixture))
    small_signal_missing["verdicts"][1]["mean"] = [0.0, 0.0, 0.0, 0.0]
    errors = validate_report(
        small_signal_missing,
        "EchelonFX_AmbientOcclusion.fx",
        "EchelonFX_AmbientOcclusion",
        2,
        required_nonzero_passes={1},
    )
    if not any("finite mean signal" in error for error in errors):
        print("self-test FAIL: a zero contribution passed the non-zero signal gate")
        return 1

    print("GPU chain report verifier self-test: 5 cases passed")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", nargs="?", type=Path)
    parser.add_argument("--effect", help="expected effect filename suffix")
    parser.add_argument("--technique", help="expected technique identifier")
    parser.add_argument("--expected-passes", type=int)
    parser.add_argument(
        "--require-nonblack-pass",
        action="append",
        type=int,
        default=[],
        help="pass index that must execute the active estimator and produce non-black output; repeat as needed",
    )
    parser.add_argument(
        "--require-nonzero-pass",
        action="append",
        type=int,
        default=[],
        help="pass index that must contain a finite mean contribution signal (>=1e-6), even when below the perceptual black threshold; repeat as needed",
    )
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return self_test()
    if args.report is None or not args.effect or not args.technique or args.expected_passes is None:
        parser.error("report, --effect, --technique and --expected-passes are required")
    if args.expected_passes <= 0:
        parser.error("--expected-passes must be positive")
    if any(index < 0 or index >= args.expected_passes for index in args.require_nonblack_pass):
        parser.error("--require-nonblack-pass indices must be within the expected pass range")
    if any(index < 0 or index >= args.expected_passes for index in args.require_nonzero_pass):
        parser.error("--require-nonzero-pass indices must be within the expected pass range")

    try:
        with args.report.open("r", encoding="utf-8") as stream:
            report = json.load(stream)
    except (OSError, json.JSONDecodeError) as exc:
        print(f"GPU chain report verifier: could not read {args.report}: {exc}", file=sys.stderr)
        return 1

    errors = validate_report(
        report,
        args.effect,
        args.technique,
        args.expected_passes,
        required_nonblack_passes=set(args.require_nonblack_pass),
        required_nonzero_passes=set(args.require_nonzero_pass),
    )
    if errors:
        for error in errors:
            print(f"FAIL: {error}", file=sys.stderr)
        print(f"GPU chain report verifier: {len(errors)} failure(s)", file=sys.stderr)
        return 1

    verdicts = report["verdicts"]
    chain_links = sum(len(item["chainedInputs"]) for item in verdicts)
    targets = sum(len(item["producedTargets"]) for item in verdicts)
    timed = sum(item["gpuTimingAvailable"] is True for item in verdicts)
    gpu_info = report.get("gpu") if isinstance(report.get("gpu"), dict) else {}
    device_info = gpu_info.get("device") if isinstance(gpu_info.get("device"), dict) else {}
    resolution = report.get("resolution") if isinstance(report.get("resolution"), dict) else {}
    device_name = device_info.get("name") or gpu_info.get("detail") or "unknown Vulkan device"
    device_type = device_info.get("type")
    device_label = f"{device_name} ({device_type})" if device_type else str(device_name)
    print(
        f"GPU execution: {gpu_info.get('mode', 'unknown')} / {device_label}; "
        f"resolution={resolution.get('width', '?')}x{resolution.get('height', '?')}"
    )
    overrides = report.get("uniformOverrides", [])
    override_text = ", ".join(
        f"{entry.get('name')}={entry.get('value')}"
        for entry in overrides
        if isinstance(entry, dict)
    ) if isinstance(overrides, list) else "invalid override metadata"
    print(f"Uniform overrides: {override_text or 'none (source defaults)'}")
    print(
        f"GPU chain report: PASS ({len(verdicts)} passes, "
        f"{chain_links} upstream bindings, {targets} published targets, "
        f"{timed}/{len(verdicts)} passes with device timestamps)"
    )

    def timing_summary(values: list[float]) -> str:
        ordered = sorted(float(value) for value in values)
        p95_index = 0.95 * (len(ordered) - 1)
        lower = math.floor(p95_index)
        upper = math.ceil(p95_index)
        fraction = p95_index - lower
        p95 = ordered[lower] * (1.0 - fraction) + ordered[upper] * fraction
        median = statistics.median(ordered)
        return f"median={median:.3f}ms p95={p95:.3f}ms n={len(ordered)}"

    for item in verdicts:
        host = timing_summary(item["timingsMs"])
        gpu_samples = item.get("gpuTimingsMs") or []
        gpu = timing_summary(gpu_samples) if item.get("gpuTimingAvailable") else "unavailable"
        print(
            f"  {item['pass']} {item.get('detail', '')}: "
            f"host[{host}] device[{gpu}] "
            f"chainedInputs={len(item['chainedInputs'])} "
            f"producedTargets={len(item['producedTargets'])}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
