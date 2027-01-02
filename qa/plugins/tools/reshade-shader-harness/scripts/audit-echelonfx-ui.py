#!/usr/bin/env python3
"""Source-driven UI contract audit for all shipped EchelonFX effects.

The checked-in manifest is a deliberate snapshot of the repository's current
public UI layout. This audit verifies technique category order, contiguous
category blocks, radio-subgroup order and membership, selected primary-control
ordering, and basic uniform annotation integrity. Semantic shader behavior
remains covered by the family and integrated harness audits.

Run:
    python qa/plugins/tools/reshade-shader-harness/scripts/audit-echelondfx-ui.py --root .
    python qa/plugins/tools/reshade-shader-harness/scripts/audit-echelondfx-ui.py --self-test
"""
from __future__ import annotations

import argparse
import json
import math
import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[5]
MANIFEST_REL = Path("qa/plugins/tools/reshade-shader-harness/config/echelonfx-ui-contracts.json")
SHADER_ROOT_REL = Path("Shaders/EchelonFX")


def _strip_comments(source: str) -> str:
    """Remove C/HLSL comments without changing strings or source line breaks."""
    out: list[str] = []
    i = 0
    state = "code"
    while i < len(source):
        ch = source[i]
        nxt = source[i + 1] if i + 1 < len(source) else ""
        if state == "code":
            if ch == '"':
                state = "string"
                out.append(ch)
                i += 1
            elif ch == "/" and nxt == "/":
                state = "line"
                out.extend((" ", " "))
                i += 2
            elif ch == "/" and nxt == "*":
                state = "block"
                out.extend((" ", " "))
                i += 2
            else:
                out.append(ch)
                i += 1
        elif state == "string":
            out.append(ch)
            if ch == "\\" and i + 1 < len(source):
                out.append(source[i + 1])
                i += 2
            else:
                if ch == '"':
                    state = "code"
                i += 1
        elif state == "line":
            if ch in "\r\n":
                out.append(ch)
                state = "code"
            else:
                out.append(" ")
            i += 1
        else:
            if ch == "*" and nxt == "/":
                out.extend((" ", " "))
                state = "code"
                i += 2
            else:
                out.append(ch if ch in "\r\n" else " ")
                i += 1
    return "".join(out)


def _find_unquoted(source: str, start: int, wanted: str) -> int:
    """Find a delimiter outside quoted strings, respecting escaped quotes."""
    quoted = False
    escaped = False
    for index in range(start, len(source)):
        ch = source[index]
        if quoted:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                quoted = False
        elif ch == '"':
            quoted = True
        elif ch == wanted:
            return index
    return -1


def _decode_string(raw: str) -> str:
    """Decode the small C-string escape subset used by ReShade UI metadata."""
    return (
        raw.replace(r"\0", "\0")
           .replace(r"\n", "\n")
           .replace(r"\r", "\r")
           .replace(r"\t", "\t")
           .replace(r"\"", '"')
           .replace(r"\\", "\\")
    )


def _read_string_expression(source: str, start: int) -> tuple[str, int] | None:
    """Read one or more adjacent C string literals at source[start:]."""
    pieces: list[str] = []
    cursor = start
    while cursor < len(source):
        while cursor < len(source) and source[cursor].isspace():
            cursor += 1
        if cursor >= len(source) or source[cursor] != '"':
            break
        cursor += 1
        raw: list[str] = []
        while cursor < len(source):
            ch = source[cursor]
            if ch == "\\" and cursor + 1 < len(source):
                raw.append(ch)
                raw.append(source[cursor + 1])
                cursor += 2
            elif ch == '"':
                cursor += 1
                break
            else:
                raw.append(ch)
                cursor += 1
        else:
            return None
        pieces.append(_decode_string("".join(raw)))
    if not pieces:
        return None
    return "".join(pieces), cursor


def _string_attribute(annotation: str, key: str) -> str | None:
    match = re.search(r"\b" + re.escape(key) + r"\s*=\s*", annotation)
    if not match:
        return None
    value = _read_string_expression(annotation, match.end())
    return value[0] if value else None


def _scalar_attribute(annotation: str, key: str) -> str | None:
    match = re.search(
        r"\b" + re.escape(key) + r"\s*=\s*([^;]+)",
        annotation,
    )
    return match.group(1).strip() if match else None


def _scan_uniforms(source: str) -> list[dict[str, Any]]:
    """Scan uniform annotations while ignoring angle brackets inside strings."""
    clean = _strip_comments(source)
    pattern = re.compile(r"\buniform\s+([A-Za-z_]\w*)\s+([A-Za-z_]\w*)\s*<")
    declarations: list[dict[str, Any]] = []
    for match in pattern.finditer(clean):
        annotation_start = match.end()
        annotation_end = _find_unquoted(clean, annotation_start, ">")
        if annotation_end < 0:
            continue
        annotation = clean[annotation_start:annotation_end]
        semicolon = _find_unquoted(clean, annotation_end + 1, ";")
        if semicolon < 0:
            continue
        suffix = clean[annotation_end + 1:semicolon].strip()
        default_match = re.match(r"=\s*(.*?)\s*$", suffix, re.S)
        default = default_match.group(1).strip() if default_match else None

        category = _string_attribute(annotation, "ui_category")
        label = _string_attribute(annotation, "ui_label")
        text = _string_attribute(annotation, "ui_text")
        items = _string_attribute(annotation, "ui_items")
        ui_type = _string_attribute(annotation, "ui_type")
        hidden = (_scalar_attribute(annotation, "hidden") or "").lower() == "true"

        declarations.append({
            "type": match.group(1),
            "name": match.group(2),
            "annotation": annotation,
            "category": category,
            "label": label,
            "text": text,
            "items": items,
            "ui_type": ui_type,
            "hidden": hidden,
            "default": default,
            "offset": match.start(),
        })
    return declarations


def _category_order(source: str) -> list[str]:
    clean = _strip_comments(source)
    match = re.search(r"\bui_category_order\s*=\s*", clean)
    if not match:
        return []
    value = _read_string_expression(clean, match.end())
    if not value:
        return []
    return [item for item in value[0].split("\0") if item]


def _group_data(declarations: list[dict[str, Any]]) -> tuple[list[str], list[tuple[str, str]], dict[str, list[str]], dict[str, list[tuple[str, list[str]]]]]:
    """Return ordered categories, subgroup headers, primary labels and sections."""
    ordered_categories: list[str] = []
    subgroup_headers: list[tuple[str, str]] = []
    primary: dict[str, list[str]] = {}
    sections: dict[str, list[tuple[str, list[str]]]] = {}
    active_section: dict[str, int | None] = {}
    last_category: str | None = None

    for declaration in declarations:
        category = declaration["category"]
        if not category or declaration["hidden"]:
            continue
        if category != last_category:
            ordered_categories.append(category)
            last_category = category
        if category not in primary:
            primary[category] = []
            sections[category] = []
            active_section[category] = None

        title = declaration["text"]
        if title is not None:
            normalized = title.lstrip("\n").strip()
            if not normalized:
                continue
            subgroup_headers.append((category, normalized))
            sections[category].append((normalized, []))
            active_section[category] = len(sections[category]) - 1
            continue

        label = declaration["label"]
        if label is None:
            continue
        section_index = active_section[category]
        if section_index is None:
            primary[category].append(label.strip())
        else:
            sections[category][section_index][1].append(label.strip())

    return ordered_categories, subgroup_headers, primary, sections


def _literal_number(value: str | None) -> float | None:
    if value is None:
        return None
    candidate = value.strip()
    if not re.fullmatch(r"[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?", candidate):
        return None
    try:
        number = float(candidate)
    except ValueError:
        return None
    return number if math.isfinite(number) else None


def _audit_source(source: str, contract: dict[str, Any], relative_path: str) -> tuple[list[str], int, int]:
    issues: list[str] = []
    declarations = _scan_uniforms(source)
    visible = [item for item in declarations if item["category"] and not item["hidden"]]
    names = [item["name"] for item in declarations]
    duplicate_names = sorted({name for name in names if names.count(name) > 1})
    if duplicate_names:
        issues.append(f"{relative_path}: duplicate uniform names: {duplicate_names}")

    for declaration in visible:
        if declaration["label"] is None:
            issues.append(f"{relative_path}: visible control {declaration['name']} has no ui_label")

    categories, headers, primary, sections = _group_data(declarations)
    expected_categories = contract.get("categoryOrder", [])
    if categories != expected_categories:
        issues.append(
            f"{relative_path}: category order differs; expected {expected_categories!r}, got {categories!r}"
        )

    technique_categories = _category_order(source)
    if technique_categories != categories:
        issues.append(
            f"{relative_path}: technique ui_category_order does not mirror declared categories; "
            f"metadata={technique_categories!r}, declarations={categories!r}"
        )
    if len(categories) != len(set(categories)):
        issues.append(f"{relative_path}: UI category declarations are not contiguous")

    expected_headers = [tuple(item) for item in contract.get("sections", [])]
    if headers != expected_headers:
        issues.append(
            f"{relative_path}: subgroup header order differs; expected {expected_headers!r}, got {headers!r}"
        )

    for category, expected_labels in contract.get("primaryControls", {}).items():
        actual_labels = primary.get(category, [])
        if actual_labels != expected_labels:
            issues.append(
                f"{relative_path}: {category} primary controls differ; "
                f"expected {expected_labels!r}, got {actual_labels!r}"
            )

    expected_groups = contract.get("groups")
    if expected_groups is not None:
        if not isinstance(expected_groups, dict):
            issues.append(f"{relative_path}: groups contract must be an object")
        else:
            if set(expected_groups) != set(categories):
                issues.append(
                    f"{relative_path}: group categories differ; "
                    f"expected {sorted(expected_groups)!r}, got {sorted(categories)!r}"
                )
            for category in categories:
                expected_group = expected_groups.get(category)
                if not isinstance(expected_group, dict):
                    issues.append(f"{relative_path}: missing group contract for {category!r}")
                    continue

                expected_primary = expected_group.get("primary", [])
                actual_primary = primary.get(category, [])
                if actual_primary != expected_primary:
                    issues.append(
                        f"{relative_path}: {category} primary controls differ; "
                        f"expected {expected_primary!r}, got {actual_primary!r}"
                    )

                expected_sections = expected_group.get("sections", [])
                if not isinstance(expected_sections, list):
                    issues.append(f"{relative_path}: {category} sections contract must be a list")
                    continue
                normalized_expected: list[tuple[str, list[str]]] = []
                for section in expected_sections:
                    if not isinstance(section, dict):
                        issues.append(f"{relative_path}: {category} has a malformed section contract")
                        continue
                    title = section.get("title")
                    controls = section.get("controls", [])
                    if not isinstance(title, str) or not isinstance(controls, list):
                        issues.append(f"{relative_path}: {category} has a malformed section title/control list")
                        continue
                    normalized_expected.append((title, controls))

                actual_sections = sections.get(category, [])
                if normalized_expected != actual_sections:
                    issues.append(
                        f"{relative_path}: {category} subgroup control order differs; "
                        f"expected {normalized_expected!r}, got {actual_sections!r}"
                    )

    for category, category_sections in sections.items():
        for title, controls in category_sections:
            if not controls:
                issues.append(f"{relative_path}: subgroup {title!r} has no controls")
            if not title.startswith(category + " : "):
                issues.append(
                    f"{relative_path}: subgroup {title!r} is not qualified by category {category!r}"
                )

    for declaration in visible:
        annotation = declaration["annotation"]
        if declaration["ui_type"] == "combo" and declaration["items"] is not None:
            options = [item for item in declaration["items"].split("\0") if item]
            if not options or len(options) != len(set(options)):
                issues.append(f"{relative_path}: {declaration['name']} has empty or duplicate combo options")
            default_index = _literal_number(declaration["default"])
            if default_index is not None and not default_index.is_integer():
                issues.append(f"{relative_path}: {declaration['name']} combo default is not an integer")
            elif default_index is not None and not 0 <= int(default_index) < len(options):
                issues.append(
                    f"{relative_path}: {declaration['name']} default {int(default_index)} "
                    f"is outside its {len(options)} options"
                )

        minimum = _literal_number(_scalar_attribute(annotation, "ui_min"))
        maximum = _literal_number(_scalar_attribute(annotation, "ui_max"))
        step = _literal_number(_scalar_attribute(annotation, "ui_step"))
        if minimum is not None and maximum is not None and minimum > maximum:
            issues.append(f"{relative_path}: {declaration['name']} has ui_min > ui_max")
        if step is not None and step <= 0.0:
            issues.append(f"{relative_path}: {declaration['name']} has a non-positive ui_step")

    return issues, len(visible), len(headers)


def _function_body(source: str, function_name: str) -> str:
    clean = _strip_comments(source)
    match = re.search(
        r"\b[A-Za-z_]\w*(?:\d)?\s+" + re.escape(function_name) + r"\s*\(",
        clean,
    )
    if not match:
        return ""
    open_brace = clean.find("{", match.end())
    if open_brace < 0:
        return ""
    depth = 0
    quoted = False
    escaped = False
    for index in range(open_brace, len(clean)):
        ch = clean[index]
        if quoted:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                quoted = False
            continue
        if ch == '"':
            quoted = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return clean[open_brace + 1:index]
    return ""


def _audit_virtual_light_shafts(source: str, relative_path: str) -> list[str]:
    issues: list[str] = []
    declarations = {item["name"]: item for item in _scan_uniforms(source)}

    if "ShaftsEnable" in source or "Enable Light Shafts" in source or "shaftsEnable" in source:
        issues.append(f"{relative_path}: a separate per-light shaft-enable toggle must not exist")

    for slot in (1, 2, 3):
        name = f"EFX_VL_Light{slot}ShaftsIntensity"
        declaration = declarations.get(name)
        if declaration is None:
            issues.append(f"{relative_path}: missing {name}")
            continue
        if declaration["type"] != "float":
            issues.append(f"{relative_path}: {name} must remain a float intensity control")
        if _literal_number(declaration["default"]) != 0.0:
            issues.append(f"{relative_path}: {name} must default to 0.0")
        if _literal_number(_scalar_attribute(declaration["annotation"], "ui_min")) != 0.0:
            issues.append(f"{relative_path}: {name} must allow zero intensity")

        gate = (
            f"EFX_VL_Light{slot}Enable && "
            f"EFX_VL_Light{slot}ShaftsIntensity > 0.0 && "
            f"EFX_VL_Light{slot}ShaftsTrackingStrength > 0.0"
        )
        coarse_body = re.sub(
            r"\s+", " ", _function_body(source, "EFX_VL_CoarseShaftsAllowed")
        )
        if gate not in coarse_body:
            issues.append(f"{relative_path}: coarse shaft gate for light {slot} must require parent enable and Shaft Intensity")
        if f"EFX_VL_Light{slot}Intensity > 0.0" in coarse_body:
            issues.append(f"{relative_path}: coarse shaft gate for light {slot} must not depend on main Intensity")

    shaft_source = re.sub(r"\s+", " ", _strip_comments(source))
    # Use one initialized result and a positive work gate. This is equivalent
    # to the negative early-return, while keeping the FXC wrapper's return
    # value defined on every path.
    shaft_gate = re.search(
        r"float3\s+result\s*=\s*0\.0\.xxx\s*;[\s\S]*?"
        r"if\s*\(\s*enable\s*&&\s*shaftsIntensity\s*>\s*0\.0\s*&&\s*trackingStrength\s*>\s*0\.0\s*\)"
        r"[\s\S]*?result\s*=\s*EFX_VL_LightShaftSource\s*\(",
        shaft_source,
    )
    if shaft_gate is None:
        issues.append(f"{relative_path}: shaft source must initialize to zero and sample only when enabled with positive Shaft Intensity")
    if "basePosition, 1.0" not in shaft_source:
        issues.append(f"{relative_path}: shaft animation must use normalized amplitude independent of main Intensity")
    if "const bool shaftsActive = shaftsIntensity > 0.0 && shaftTrackingStrength > 0.0;" not in source:
        issues.append(f"{relative_path}: Shaft Intensity and independent Tracking Strength must both be positive for shaft activation")
    if re.search(r"\bshaftsEnable\b", source):
        issues.append(f"{relative_path}: EvaluateLight or a call site still accepts a separate shaft-enable argument")
    if "bool shaftsEnable" in source:
        issues.append(f"{relative_path}: a separate shaft-enable parameter remains in a function signature")

    evaluate_body = _function_body(source, "EFX_VL_EvaluateLight")
    if not evaluate_body and "EFX_VL_EvaluateLight(" not in source:
        issues.append(f"{relative_path}: EFX_VL_EvaluateLight implementation is missing")

    return issues


def _self_test() -> int:
    sample = r'''
        // A comment must not create a fake control.
        technique EFX_Test < ui_category_order = "Primary\0Secondary\0"; > { }
        uniform int EFX_TestMode < ui_category = "Primary"; ui_label = "Mode";
            ui_type = "combo"; ui_items = "Off\0On\0"; > = 1;
        uniform int EFX_TestHeader < ui_category = "Primary"; ui_type = "radio";
            ui_label = " "; ui_text = "\nPrimary : Projection";
            ui_tooltip = "The character > must not end the annotation."; > = 0;
        uniform float EFX_TestValue < ui_category = "Primary"; ui_label = "Value";
            ui_min = 0.0; ui_max = 1.0; ui_step = 0.1; > = 0.5;
        uniform bool EFX_TestEnable < ui_category = "Secondary"; ui_label = "Enable"; > = true;
    '''
    contract = {
        "categoryOrder": ["Primary", "Secondary"],
        "sections": [["Primary", "Primary : Projection"]],
        "primaryControls": {"Secondary": ["Enable"]},
        "groups": {
            "Primary": {
                "primary": ["Mode"],
                "sections": [{"title": "Primary : Projection", "controls": ["Value"]}],
            },
            "Secondary": {"primary": ["Enable"], "sections": []},
        },
    }
    issues, controls, sections = _audit_source(sample, contract, "SelfTest.fx")
    if issues or controls != 4 or sections != 1:
        print(f"self-test failed: parser/contract baseline: {issues}, controls={controls}, sections={sections}", file=sys.stderr)
        return 1

    wrong_order = dict(contract)
    wrong_order["categoryOrder"] = ["Secondary", "Primary"]
    issues, _, _ = _audit_source(sample, wrong_order, "SelfTest.fx")
    if not any("category order differs" in issue for issue in issues):
        print("self-test failed: category-order drift was not detected", file=sys.stderr)
        return 1

    wrong_primary = {
        **contract,
        "groups": {
            **contract["groups"],
            "Primary": {**contract["groups"]["Primary"], "primary": []},
        },
    }
    issues, _, _ = _audit_source(sample, wrong_primary, "SelfTest.fx")
    if not any("Primary primary controls differ" in issue for issue in issues):
        print("self-test failed: nested primary-control drift was not detected", file=sys.stderr)
        return 1

    wrong_section_controls = {
        **contract,
        "groups": {
            **contract["groups"],
            "Primary": {
                **contract["groups"]["Primary"],
                "sections": [{"title": "Primary : Projection", "controls": []}],
            },
        },
    }
    issues, _, _ = _audit_source(sample, wrong_section_controls, "SelfTest.fx")
    if not any("Primary subgroup control order differs" in issue for issue in issues):
        print("self-test failed: subgroup-control drift was not detected", file=sys.stderr)
        return 1

    empty_group = sample.replace(
        'ui_text = "\\nPrimary : Projection";',
        'ui_text = "\\nPrimary : Empty";',
    )
    issues, _, _ = _audit_source(empty_group, contract, "SelfTest.fx")
    if not any("subgroup header order differs" in issue for issue in issues):
        print("self-test failed: subgroup drift was not detected", file=sys.stderr)
        return 1

    shaft_sample = r'''
        uniform float EFX_VL_Light1ShaftsIntensity < ui_min = 0.0; > = 0.0;
        uniform float EFX_VL_Light2ShaftsIntensity < ui_min = 0.0; > = 0.0;
        uniform float EFX_VL_Light3ShaftsIntensity < ui_min = 0.0; > = 0.0;
        uniform float EFX_VL_Light1ShaftsTrackingStrength = 1.0;
        uniform float EFX_VL_Light2ShaftsTrackingStrength = 1.0;
        uniform float EFX_VL_Light3ShaftsTrackingStrength = 1.0;
        bool EFX_VL_Light1Enable = true, EFX_VL_Light2Enable = true, EFX_VL_Light3Enable = true;
        float EFX_VL_Light1Intensity = 0.0, EFX_VL_Light2Intensity = 0.0, EFX_VL_Light3Intensity = 0.0;
        float3 basePosition = 0.0.xxx;
        bool EFX_VL_CoarseShaftsAllowed() {
            return (EFX_VL_Light1Enable && EFX_VL_Light1ShaftsIntensity > 0.0 && EFX_VL_Light1ShaftsTrackingStrength > 0.0)
                || (EFX_VL_Light2Enable && EFX_VL_Light2ShaftsIntensity > 0.0 && EFX_VL_Light2ShaftsTrackingStrength > 0.0)
                || (EFX_VL_Light3Enable && EFX_VL_Light3ShaftsIntensity > 0.0 && EFX_VL_Light3ShaftsTrackingStrength > 0.0);
        }
        void EFX_VL_AnimateLight(float3 position, float intensity) {}
        float3 EFX_VL_SampleShaftSourceForLight(bool enable, float shaftsIntensity) {
            float3 result = 0.0.xxx;
            if (enable && shaftsIntensity > 0.0 && trackingStrength > 0.0) {
                EFX_VL_AnimateLight(basePosition, 1.0);
                result = EFX_VL_LightShaftSource(uv, lightUV, color, haloRadius, reach, true, threshold, softKnee, qualityLadder);
            }
            return result;
        }
        void EFX_VL_EvaluateLight(float shaftsIntensity) {
            const float shaftTrackingStrength = EFX_VL_Light1ShaftsTrackingStrength;
            const bool shaftsActive = shaftsIntensity > 0.0 && shaftTrackingStrength > 0.0;
        }
    '''
    shaft_issues = _audit_virtual_light_shafts(shaft_sample, "VirtualLightsSelfTest.fx")
    if shaft_issues:
        print(f"self-test failed: line-wrapped Shaft Intensity gate: {shaft_issues}", file=sys.stderr)
        return 1

    coupled_shaft_sample = shaft_sample.replace(
        "EFX_VL_Light1Enable && EFX_VL_Light1ShaftsIntensity > 0.0",
        "EFX_VL_Light1Enable && EFX_VL_Light1Intensity > 0.0 && EFX_VL_Light1ShaftsIntensity > 0.0",
        1,
    )
    if not any("must not depend on main Intensity" in issue
               for issue in _audit_virtual_light_shafts(coupled_shaft_sample, "VirtualLightsSelfTest.fx")):
        print("self-test failed: main Intensity coupling regression was not detected", file=sys.stderr)
        return 1
    separate_toggle = shaft_sample + '\nuniform bool EFX_VL_Light1ShaftsEnable < ui_label = "Enable Light Shafts"; > = false;'
    if not any("separate per-light shaft-enable toggle" in issue
               for issue in _audit_virtual_light_shafts(separate_toggle, "VirtualLightsSelfTest.fx")):
        print("self-test failed: independent shaft-enable regression was not detected", file=sys.stderr)
        return 1

    print("EchelonFX UI audit self-test: PASS (parser, metadata, ordering and regression checks)")
    return 0


def run_audit(root: Path, manifest_path: Path | None = None) -> int:
    manifest_file = manifest_path or (root / MANIFEST_REL)
    try:
        manifest = json.loads(manifest_file.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"EchelonFX UI audit: cannot load manifest {manifest_file}: {exc}", file=sys.stderr)
        return 1

    effects = manifest.get("effects")
    if manifest.get("schemaVersion") != 1 or not isinstance(effects, dict):
        print("EchelonFX UI audit: unsupported or malformed manifest schema", file=sys.stderr)
        return 1

    shader_root = root / SHADER_ROOT_REL
    actual_files = {
        path.relative_to(shader_root).as_posix()
        for path in shader_root.rglob("*.fx")
    } if shader_root.is_dir() else set()
    expected_files = set(effects)
    failures: list[str] = []
    for missing in sorted(expected_files - actual_files):
        failures.append(f"manifest effect is missing from the source tree: {missing}")
    for extra in sorted(actual_files - expected_files):
        failures.append(f"unmanifested EchelonFX effect source: {extra}")

    total_controls = 0
    total_sections = 0
    for relative_path, contract in effects.items():
        source_path = shader_root / relative_path
        try:
            source = source_path.read_text(encoding="utf-8")
        except OSError as exc:
            failures.append(f"{relative_path}: cannot read source: {exc}")
            continue

        issues, controls, sections = _audit_source(source, contract, relative_path)
        total_controls += controls
        total_sections += sections
        failures.extend(issues)

        if relative_path == "Lighting/EchelonFX_VirtualLights.fx":
            failures.extend(_audit_virtual_light_shafts(source, relative_path))

    if failures:
        print(f"EchelonFX UI audit: FAIL ({len(failures)} findings, {len(effects)} effects)")
        for issue in failures:
            print(f"  - {issue}")
        return 1

    print(
        f"EchelonFX UI audit: PASS ({len(effects)} effects, "
        f"{total_controls} visible controls, {total_sections} radio subgroups)"
    )
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT,
                        help="repository root containing Shaders/ and qa/plugins/tools/reshade-shader-harness/")
    parser.add_argument("--manifest", type=Path, default=None,
                        help="optional path to the UI contract JSON")
    parser.add_argument("--self-test", action="store_true",
                        help="run parser and regression self-tests")
    args = parser.parse_args(argv)
    if args.self_test:
        return _self_test()
    return run_audit(args.root.resolve(), args.manifest.resolve() if args.manifest else None)


if __name__ == "__main__":
    raise SystemExit(main())
