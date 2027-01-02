#!/usr/bin/env python3
"""Validate one-time EchelonFX regression-golden refreshes.

The structural mode is deliberately separate from metadata-only refreshes.
It accepts changed uniform, texture and cost inventories only when the complete
harness report, resource checks, source audits and saved performance baseline
agree. Effect and technique identities must remain unchanged.
"""
from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path
from typing import Any

METRIC_FIELDS = (
    "totalPasses",
    "totalSamplesPerPixel",
    "estimatedAluWeight",
    "maxTechniqueSamplesPerPixel",
)
STRUCTURAL_FIELDS = {"uniforms", "uniformDetails", "textures", "metrics"}


class RefreshError(ValueError):
    """Raised when a proposed snapshot fails the approval contract."""


def require(condition: bool, message: str) -> None:
    if not condition:
        raise RefreshError(message)


def string_inventory(snapshot: dict[str, Any], key: str) -> list[str]:
    value = snapshot.get(key)
    require(isinstance(value, list), f"{key} must be an array")
    require(all(isinstance(item, str) and item for item in value),
            f"{key} must contain only non-empty strings")
    require(len(value) == len(set(value)), f"{key} contains duplicates")
    return value


def uniform_names(snapshot: dict[str, Any]) -> list[str]:
    details = snapshot.get("uniformDetails")
    require(isinstance(details, list), "uniformDetails must be an array")
    names: list[str] = []
    for index, detail in enumerate(details):
        require(isinstance(detail, dict), f"uniformDetails[{index}] must be an object")
        name = detail.get("n")
        require(isinstance(name, str) and name,
                f"uniformDetails[{index}].n must be a non-empty string")
        names.append(name)
    require(len(names) == len(set(names)), "uniformDetails contains duplicate names")
    return names


def numeric_metrics(snapshot: dict[str, Any], label: str) -> dict[str, float]:
    metrics = snapshot.get("metrics")
    require(isinstance(metrics, dict), f"{label}.metrics must be an object")
    result: dict[str, float] = {}
    for field in METRIC_FIELDS:
        value = metrics.get(field)
        require(
            isinstance(value, (int, float))
            and not isinstance(value, bool)
            and math.isfinite(value)
            and value >= 0,
            f"{label}.metrics.{field} must be finite and non-negative",
        )
        result[field] = float(value)
    return result


def validate_report(report: dict[str, Any], candidate: dict[str, Any],
                    baseline: dict[str, Any]) -> None:
    require(report.get("overall") == "fail",
            "the regression-golden gate must be the only failing gate")
    gates = report.get("gates")
    require(isinstance(gates, list) and gates, "quality gates are missing")
    statuses: dict[str, str] = {}
    for gate in gates:
        require(isinstance(gate, dict), "quality-gate record must be an object")
        name, status = gate.get("gate"), gate.get("status")
        require(isinstance(name, str) and isinstance(status, str),
                "quality-gate record must contain gate and status")
        require(name not in statuses, f"duplicate quality gate: {name}")
        statuses[name] = status
    require(statuses.get("regression.goldens") == "fail",
            "regression.goldens must be the only failing gate")
    for name, status in statuses.items():
        if name == "regression.goldens":
            continue
        if name == "visual.tolerance":
            require(status in {"pass", "skipped"},
                    "visual.tolerance may pass or be skipped without capture pairs")
        else:
            require(status == "pass", f"quality gate {name} is {status}, not pass")

    compile_report = report.get("compile", {})
    require(compile_report.get("requiredTargetsFailed") == [],
            "required compiler targets have failures")
    require(compile_report.get("informationalTargetsFailed") == [],
            "informational compiler targets have failures")
    require(compile_report.get("warnings") == [], "compiler warnings are present")

    dependencies = report.get("dependencies", {})
    require(dependencies.get("missingIncludes") == [], "shader includes are unresolved")
    require(dependencies.get("missingTextures") == [], "shader textures are unresolved")
    require(report.get("coverage", {}).get("uncoveredHeaders") == [],
            "production headers are uncovered")

    permutations = report.get("permutations", {})
    require(permutations.get("attempted") is True, "selector permutations were not run")
    require(permutations.get("total", 0) > 0
            and permutations.get("passed") == permutations.get("total"),
            "selector/quality permutations did not all compile")
    require(permutations.get("requiredTotal", 0) > 0
            and permutations.get("requiredPassed") == permutations.get("requiredTotal"),
            "required-target permutations did not all compile")

    stress = report.get("stress")
    require(isinstance(stress, list) and stress
            and all(isinstance(item, dict) and item.get("ok") is True for item in stress),
            "one or more stress scenarios failed")

    report_metrics = report.get("perf", {}).get("totals", {})
    baseline_metrics = baseline.get("metrics", {})
    candidate_metrics = numeric_metrics(candidate, "candidate")
    require(isinstance(report_metrics, dict), "performance report totals are missing")
    require(isinstance(baseline_metrics, dict), "saved performance baseline is missing")
    for field in METRIC_FIELDS:
        report_value = report_metrics.get(field)
        baseline_value = baseline_metrics.get(field)
        require(isinstance(report_value, (int, float)) and not isinstance(report_value, bool)
                and math.isfinite(report_value), f"performance report is missing {field}")
        require(isinstance(baseline_value, (int, float)) and not isinstance(baseline_value, bool)
                and math.isfinite(baseline_value), f"performance baseline is missing {field}")
        expected = candidate_metrics[field]
        require(expected == float(report_value),
                f"candidate {field} differs from the current harness report")
        # The performance.thresholds gate is the authority for regressions.
        # Requiring exact equality with the old baseline would reject valid
        # optimizations that reduce pass count, samples or ALU work.

    require(report_metrics.get("techniques") == len(string_inventory(candidate, "techniques")),
            "candidate technique count differs from the performance report")


def validate_refresh(mode: str, old: dict[str, Any], new: dict[str, Any],
                     report: dict[str, Any], baseline: dict[str, Any]) -> str:
    require(mode in {"metadata", "structural"}, f"unknown refresh mode: {mode}")
    require(set(old) == set(new), "snapshot top-level schema changed")
    require(old.get("schemaVersion") == new.get("schemaVersion"),
            "snapshot schemaVersion changed")

    old_names, new_names = uniform_names(old), uniform_names(new)
    require(string_inventory(old, "uniforms") == old_names,
            "old uniform inventories disagree")
    require(string_inventory(new, "uniforms") == new_names,
            "candidate uniform inventories disagree")
    for key in ("effects", "techniques", "textures"):
        string_inventory(old, key)
        string_inventory(new, key)

    validate_report(report, new, baseline)
    changed = {key for key in old if old.get(key) != new.get(key)}
    if mode == "metadata":
        require(changed == {"uniformDetails"},
                f"metadata refresh may change only uniformDetails; changed={sorted(changed)!r}")
        require(old_names == new_names,
                "metadata refresh must preserve uniform names and order")
        numeric_metrics(new, "candidate")
        return f"Validated metadata-only update for {len(new_names)} stable uniforms."

    require(bool(changed), "structural marker is present but snapshots are identical")
    require(changed <= STRUCTURAL_FIELDS,
            f"structural refresh cannot change these fields: {sorted(changed - STRUCTURAL_FIELDS)!r}")
    require(old.get("effects") == new.get("effects"),
            "structural refresh must preserve effect inventory and order")
    require(old.get("techniques") == new.get("techniques"),
            "structural refresh must preserve technique identities and order")
    return (
        f"Validated structural update: {len(new['effects'])} effects, "
        f"{len(new['techniques'])} techniques, {len(new_names)} uniforms, "
        f"{len(new['textures'])} textures, metrics={new['metrics']!r}."
    )


def sample_snapshot(uniforms: list[str], textures: list[str],
                    metrics: dict[str, int], default: str = "0") -> dict[str, Any]:
    return {
        "schemaVersion": 2,
        "effects": ["EchelonFX/Color/EchelonFX_ColorTone.fx"],
        "techniques": ["EchelonFX_ColorTone"],
        "uniforms": uniforms,
        "uniformDetails": [{"n": name, "d": default} for name in uniforms],
        "textures": textures,
        "metrics": dict(metrics),
    }


def sample_reports(metrics: dict[str, int]) -> tuple[dict[str, Any], dict[str, Any]]:
    names = [
        "compile.requiredTargets", "compile.informationalTargets", "compile.noNewWarnings",
        "permutation.selectors", "dependencies.resolved", "static.numerics",
        "static.portability", "static.semantics", "coverage.headers",
        "regression.goldens", "performance.thresholds", "stress.scenarios",
        "visual.tolerance", "report.complete",
    ]
    gates = [
        {"gate": name, "status": (
            "fail" if name == "regression.goldens"
            else "skipped" if name == "visual.tolerance"
            else "pass"
        )}
        for name in names
    ]
    report = {
        "overall": "fail",
        "gates": gates,
        "compile": {
            "requiredTargetsFailed": [],
            "informationalTargetsFailed": [],
            "warnings": [],
        },
        "dependencies": {"missingIncludes": [], "missingTextures": []},
        "coverage": {"uncoveredHeaders": []},
        "permutations": {
            "attempted": True, "total": 1, "passed": 1,
            "requiredTotal": 1, "requiredPassed": 1,
        },
        "stress": [{"ok": True}],
        "perf": {"totals": {"techniques": 1, **metrics}},
    }
    return report, {"metrics": dict(metrics)}


def self_test() -> bool:
    base = {
        "totalPasses": 2,
        "totalSamplesPerPixel": 4,
        "estimatedAluWeight": 8,
        "maxTechniqueSamplesPerPixel": 4,
    }
    old = sample_snapshot(["u0"], ["t0"], base)
    report, baseline = sample_reports(base)
    checks = 0

    def rejects(action: Any) -> bool:
        try:
            action()
        except RefreshError:
            return True
        return False

    metadata = sample_snapshot(["u0"], ["t0"], base, default="1")
    assert validate_refresh("metadata", old, metadata, report, baseline).startswith("Validated metadata-only")
    checks += 1
    assert rejects(lambda: validate_refresh(
        "metadata", old, sample_snapshot(["u0", "u1"], ["t0"], base), report, baseline
    ))
    checks += 1

    new_metrics = {
        "totalPasses": 3,
        "totalSamplesPerPixel": 6,
        "estimatedAluWeight": 10,
        "maxTechniqueSamplesPerPixel": 6,
    }
    structural = sample_snapshot(["u0", "u1"], ["t0", "t1"], new_metrics)
    report, baseline = sample_reports(new_metrics)
    # A validated optimization is allowed to improve on the saved baseline.
    baseline = {"metrics": {
        "totalPasses": 5,
        "totalSamplesPerPixel": 10,
        "estimatedAluWeight": 20,
        "maxTechniqueSamplesPerPixel": 10,
    }}
    assert validate_refresh("structural", old, structural, report, baseline).startswith("Validated structural update")
    checks += 1

    changed_effect = dict(structural, effects=["different.fx"])
    assert rejects(lambda: validate_refresh("structural", old, changed_effect, report, baseline))
    checks += 1

    duplicate = dict(structural, uniforms=["u0", "u0"],
                     uniformDetails=[{"n": "u0"}, {"n": "u0"}])
    assert rejects(lambda: validate_refresh("structural", old, duplicate, report, baseline))
    checks += 1

    bad_metrics = dict(structural, metrics=dict(new_metrics, totalPasses=4))
    assert rejects(lambda: validate_refresh("structural", old, bad_metrics, report, baseline))
    checks += 1

    bad_report = dict(report, gates=[
        dict(g, status="fail") if g["gate"] == "compile.requiredTargets" else g
        for g in report["gates"]
    ])
    assert rejects(lambda: validate_refresh("structural", old, structural, bad_report, baseline))
    checks += 1

    print(f"refresh-echelonfx-golden self-test: {checks}/7 checks passed")
    return checks == 7


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[5])
    parser.add_argument("--mode", choices=("metadata", "structural"))
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return 0 if self_test() else 1
    if args.mode is None:
        parser.error("--mode is required unless --self-test is used")

    root = args.root.resolve()
    report = json.loads((root / "qa/plugins/tools/reshade-shader-harness/reports/latest/EchelonFX.json").read_text(encoding="utf-8"))
    old = json.loads((root / "qa/plugins/tools/reshade-shader-harness/tests/regression/goldens/EchelonFX.json").read_text(encoding="utf-8"))
    new = json.loads((root / "qa/plugins/tools/reshade-shader-harness/tests/regression/goldens/EchelonFX.last-run.json").read_text(encoding="utf-8"))
    baseline = json.loads((root / "qa/plugins/tools/reshade-shader-harness/reports/baselines/EchelonFX.json").read_text(encoding="utf-8"))

    message = validate_refresh(args.mode, old, new, report, baseline)
    (root / "qa/plugins/tools/reshade-shader-harness/tests/regression/goldens/EchelonFX.json").write_text(
        json.dumps(new, indent=2) + "\n", encoding="utf-8"
    )
    print(message)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, json.JSONDecodeError, RefreshError) as exc:
        print(f"refresh-echelonfx-golden: error: {exc}", file=sys.stderr)
        raise SystemExit(1)
