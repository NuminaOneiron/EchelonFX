#!/usr/bin/env python3
"""Deterministic source and UI contract audit for EchelonFX Reconstruction.

This audit covers Temporal Stabilization, Spatial Anti-Aliasing, Spatial
Denoising and the multi-pass Atrous Denoiser. It checks implementation order,
central quality routing, effect pass/resource ownership, region-scoped local
post-processing, numerical safety guards, tooltips and recursive includes.
It complements (but does not replace) FXC/SPIR-V compilation or GPU image tests.
"""
from __future__ import annotations

import argparse
import json
import re
import struct
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[5]
QUALITY_ITEMS = ["Performance", "Balanced", "Quality", "Ultra", "Global"]
EXTERNAL_INCLUDES = {"reshade.fxh", "reshadeui.fxh"}

EFFECTS: dict[str, dict[str, Any]] = {
    "TemporalStabilization": {
        "file": "EchelonFX_TemporalStabilization.fx",
        "path": "Shaders/EchelonFX/Reconstruction/EchelonFX_TemporalStabilization.fx",
        "prefix": "EFX_TAA_",
        "technique": "EchelonFX_TemporalStabilization",
        "quality": "EFX_TAA_Quality",
        "selector": "EFX_TAA_OutputMode",
        "selector_label": "Output Mode",
        "selector_items": [
            "Temporal Stabilization",
            "Motion Blur (Estimated Flow)",
            "Filtered Motion Blur",
        ],
        "passes": ["ResolveTemporal", "Output", "StoreColorHistory", "StoreDepthHistory"],
        "categories": [
            "Temporal Stabilization", "Motion Vectors",
            "Debanding & Dithering", "Debug",
        ],
        "debug_dd": "debugMode >= 12 && debugMode <= 14",
        "depth_gate": "EFX_Kernel_DepthGateD",
    },
    "SpatialAA": {
        "file": "EchelonFX_SpatialAA.fx",
        "path": "Shaders/EchelonFX/Reconstruction/EchelonFX_SpatialAA.fx",
        "prefix": "EFX_AA_",
        "technique": "EchelonFX_SpatialAA",
        "quality": "EFX_AA_Quality",
        "selector": "EFX_AA_Implementation",
        "selector_label": "Implementation",
        "selector_items": [
            "Luma Edge AA", "Color Edge AA", "Soft Spatial AA",
            "Directional 8-Tap Resolve", "SMAA-Style Edge Detect",
        ],
        "passes": ["SpatialAA"],
        "categories": ["Spatial Anti-Aliasing", "Debanding & Dithering", "Debug"],
        "debug_dd": "debugMode >= 7 && debugMode <= 9",
        "depth_gate": "EFX_Kernel_DepthGateD",
    },
    "SpatialDenoiser": {
        "file": "EchelonFX_SpatialDenoiser.fx",
        "path": "Shaders/EchelonFX/Reconstruction/EchelonFX_SpatialDenoiser.fx",
        "prefix": "EFX_DN_",
        "technique": "EchelonFX_SpatialDenoiser",
        "quality": "EFX_DN_Quality",
        "selector": "EFX_DN_Implementation",
        "selector_label": "Implementation",
        "selector_items": [
            "Cross-Bilateral 5-Tap", "Atrous-Inspired 9-Tap",
            "Impulse / Firefly Clamp", "Variance-Guided Adaptive Filter",
        ],
        "passes": ["SpatialDenoiser"],
        "categories": ["Spatial Denoising", "Debanding & Dithering", "Debug"],
        "debug_dd": "debugMode >= 7 && debugMode <= 9",
        "depth_gate": "EFX_Kernel_DepthGateD",
    },
    "AtrousDenoiser": {
        "file": "EchelonFX_AtrousDenoiser.fx",
        "path": "Shaders/EchelonFX/Reconstruction/EchelonFX_AtrousDenoiser.fx",
        "prefix": "EFX_ATR_",
        "technique": "EchelonFX_AtrousDenoiser",
        "quality": "EFX_ATR_Quality",
        "selector": "EFX_ATR_Implementation",
        "selector_label": "Implementation",
        "selector_default": "0",
        "selector_items": [
            "Conservative 0.75/1.5/3", "Standard 1/2/4", "Wide 2/4/8",
        ],
        "passes": ["AtrousStep1", "AtrousStep2", "AtrousStep4Composite"],
        "categories": ["Multi-Pass Atrous", "Debanding & Dithering", "Debug"],
        "debug_dd": "debugMode >= 9 && debugMode <= 11",
        "depth_gate": "EFX_Kernel_DepthGateD",
    },
}


def strip_comments(source: str) -> str:
    """Remove comments without changing quoted UI strings or line positions."""
    out: list[str] = []
    i = 0
    state = "code"
    while i < len(source):
        ch = source[i]
        nxt = source[i + 1] if i + 1 < len(source) else ""
        if state == "code":
            if ch == '"':
                out.append(ch)
                state = "string"
                i += 1
            elif ch == "/" and nxt == "/":
                out.extend("  ")
                state = "line"
                i += 2
            elif ch == "/" and nxt == "*":
                out.extend("  ")
                state = "block"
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
            if ch == "\n":
                out.append("\n")
                state = "code"
            else:
                out.append(" ")
            i += 1
        else:
            if ch == "*" and nxt == "/":
                out.extend("  ")
                state = "code"
                i += 2
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
    return "".join(out)


def decode_fx_string(value: str) -> str:
    """Decode the escapes used by ReShade FX UI strings."""
    return (value.replace(r"\0", "\0")
                 .replace(r"\n", "\n")
                 .replace(r"\r", "\r")
                 .replace(r"\"", '"')
                 .replace(r"\\", "\\"))


def _closing_angle(source: str, start: int) -> int:
    quoted = False
    escaped = False
    for index in range(start, len(source)):
        char = source[index]
        if quoted:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quoted = False
        elif char == '"':
            quoted = True
        elif char == ">":
            return index
    return -1


def _read_default(source: str, start: int) -> str:
    quoted = False
    escaped = False
    for index in range(start, len(source)):
        char = source[index]
        if quoted:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quoted = False
        elif char == '"':
            quoted = True
        elif char == ";":
            return source[start:index].strip()
    return ""


def _read_ui_string(annotation: str, key: str) -> str:
    match = re.search(
        r"\b" + re.escape(key) + r'\s*=\s*"((?:\\.|[^"])*)"',
        annotation,
    )
    return decode_fx_string(match.group(1)) if match else ""


def _read_tooltip(annotation: str) -> str:
    match = re.search(
        r"\bui_tooltip\s*=\s*((?:" + r'"(?:\\.|[^"])*"\s*)+);',
        annotation,
    )
    if not match:
        return ""
    return "".join(
        decode_fx_string(part)
        for part in re.findall(r'"((?:\\.|[^"])*)"', match.group(1))
    )


def parse_uniforms(source: str) -> dict[str, dict[str, str]]:
    """Parse UI-annotated uniforms and defaults, skipping hidden source uniforms."""
    clean = strip_comments(source)
    result: dict[str, dict[str, str]] = {}
    declaration = re.compile(r"\buniform\s+([A-Za-z_]\w*)\s+([A-Za-z_]\w*)\s*<")
    position = 0
    while match := declaration.search(clean, position):
        kind, name = match.group(1), match.group(2)
        close = _closing_angle(clean, match.end())
        if close < 0:
            break
        annotation = clean[match.end():close]
        value_start = close + 1
        while value_start < len(clean) and clean[value_start].isspace():
            value_start += 1
        default = ""
        if value_start < len(clean) and clean[value_start] == "=":
            default = _read_default(clean, value_start + 1)
        label = _read_ui_string(annotation, "ui_label")
        if label or "ui_category" in annotation:
            result[name] = {
                "type": kind,
                "annotation": annotation,
                "default": default,
                "label": label,
                "category": _read_ui_string(annotation, "ui_category"),
                "items": _read_ui_string(annotation, "ui_items"),
                "tooltip": _read_tooltip(annotation),
            }
        position = close + 1
    return result


def parse_items(raw: str) -> list[str]:
    return [item for item in raw.split("\0") if item]


def normalize_tooltip(value: str) -> str:
    """Normalize visual line breaks for semantic tooltip contract checks."""
    return re.sub(r"\s+", " ", value).strip()


def function_body(source: str, name: str) -> str:
    """Extract a function body, including ReShade pixel-shader return semantics."""
    clean = strip_comments(source)
    # Anchor at a declaration line so call sites and macro expansions cannot
    # be mistaken for a function definition.
    pattern = re.compile(
        r"(?m)^\s*(?:[A-Za-z_]\w*\s+)+" + re.escape(name) + r"\s*\("
    )
    match = pattern.search(clean)
    if not match:
        return ""

    open_paren = clean.find("(", match.start(), match.end())
    depth = 1
    index = open_paren + 1
    while index < len(clean) and depth:
        char = clean[index]
        if char == '"':
            index += 1
            while index < len(clean) and clean[index] != '"':
                if clean[index] == "\\":
                    index += 1
                index += 1
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
        index += 1
    if depth != 0:
        return ""

    # Pixel-shader signatures append a return semantic such as ': SV_Target'
    # after ')'. Locate the opening brace only after the full signature.
    open_at = clean.find("{", index)
    semicolon = clean.find(";", index)
    if open_at < 0 or (semicolon >= 0 and semicolon < open_at):
        return ""

    brace_depth = 0
    quoted = False
    escaped = False
    for cursor in range(open_at, len(clean)):
        char = clean[cursor]
        if quoted:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quoted = False
        elif char == '"':
            quoted = True
        elif char == "{":
            brace_depth += 1
        elif char == "}":
            brace_depth -= 1
            if brace_depth == 0:
                return clean[open_at + 1:cursor]
    return ""


def extract_braced_block(source: str, anchor: str) -> str:
    """Return the balanced brace body immediately following an anchor.

    The caller supplies comment-stripped shader source, so braces in comments
    cannot affect the scan. Nested control-flow blocks are preserved.
    """
    start = source.find(anchor)
    if start < 0:
        return ""
    open_at = source.find("{", start + len(anchor))
    if open_at < 0:
        return ""

    depth = 0
    for index in range(open_at, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[open_at + 1:index]
    return ""


def extract_calls(source: str, name: str) -> list[list[str]]:
    """Extract calls with balanced parentheses and top-level comma splitting."""
    clean = strip_comments(source)
    calls: list[list[str]] = []
    for match in re.finditer(r"\b" + re.escape(name) + r"\s*\(", clean):
        open_at = clean.find("(", match.start(), match.end())
        depth = 1
        start = open_at + 1
        args: list[str] = []
        index = start
        while index < len(clean):
            char = clean[index]
            if char == '"':
                index += 1
                while index < len(clean) and clean[index] != '"':
                    if clean[index] == "\\":
                        index += 1
                    index += 1
            elif char == "(":
                depth += 1
            elif char == ")":
                depth -= 1
                if depth == 0:
                    args.append(clean[start:index].strip())
                    break
            elif char == "," and depth == 1:
                args.append(clean[start:index].strip())
                start = index + 1
            index += 1
        if depth == 0:
            calls.append(args)
    return calls


def resolve_include(root: Path, parent: Path, include: str) -> Path | None:
    normalized = include.replace("\\", "/")
    if normalized.lower() in EXTERNAL_INCLUDES:
        return None
    candidates = [
        parent / normalized,
        root / normalized,
        root / "Shaders/EchelonFX/Core" / normalized,
    ]
    for candidate in candidates:
        if candidate.is_file():
            try:
                candidate.resolve().relative_to(root.resolve())
            except ValueError:
                continue
            return candidate.resolve()
    return None


def audit_include_closure(root: Path, entry: Path, errors: list[str]) -> set[Path]:
    visited: set[Path] = set()
    active: set[Path] = set()

    def visit(path: Path) -> None:
        path = path.resolve()
        if path in active:
            errors.append(f"{path.relative_to(root)}: include cycle")
            return
        if path in visited:
            return
        active.add(path)
        visited.add(path)
        source = strip_comments(path.read_text(encoding="utf-8", errors="replace"))
        includes = re.findall(r'^\s*#\s*include\s*["<]([^">]+)[">]', source, re.M)
        for include in includes:
            target = resolve_include(root, path.parent, include)
            if target is None:
                if include.lower() not in EXTERNAL_INCLUDES:
                    errors.append(f"{path.relative_to(root)}: unresolved include {include!r}")
                continue
            visit(target)
        active.remove(path)

    visit(entry)
    return visited


def _technique_metadata(source: str, technique: str) -> tuple[list[str], str]:
    clean = strip_comments(source)
    match = re.search(
        r"\btechnique\s+" + re.escape(technique) + r"\s*<([\s\S]*?)>\s*\{",
        clean,
    )
    if not match:
        return [], ""
    header = match.group(1)
    open_at = clean.find("{", match.end() - 1)
    depth = 0
    for index in range(open_at, len(clean)):
        if clean[index] == "{":
            depth += 1
        elif clean[index] == "}":
            depth -= 1
            if depth == 0:
                body = clean[open_at + 1:index]
                passes = re.findall(r"\bpass\s+([A-Za-z_]\w*)", body)
                order = parse_items(_read_ui_string(header, "ui_category_order"))
                return passes, "\0".join(order)
    return [], ""


def _expect(condition: bool, message: str, errors: list[str]) -> None:
    if not condition:
        errors.append(message)


def audit(root: Path) -> tuple[int, list[str]]:
    errors: list[str] = []
    checks = 0
    contract_path = root / "qa/plugins/tools/reshade-shader-harness/config/echelonfx-ui-contracts.json"
    try:
        contracts = json.loads(contract_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return 0, [f"qa/plugins/tools/reshade-shader-harness/config/echelonfx-ui-contracts.json: {exc}"]

    resource_path = root / "Shaders/EchelonFX/resource-policy.json"
    try:
        resource_doc = json.loads(resource_path.read_text(encoding="utf-8"))
        resource_effects = {
            entry.get("file"): entry
            for entry in resource_doc.get("effects", [])
            if isinstance(entry, dict) and entry.get("file")
        }
    except (OSError, json.JSONDecodeError) as exc:
        return 0, [f"Shaders/EchelonFX/resource-policy.json: {exc}"]

    for key, spec in EFFECTS.items():
        rel = spec["path"]
        path = root / rel
        if not path.is_file():
            errors.append(f"{rel}: missing effect source")
            continue
        source = path.read_text(encoding="utf-8", errors="replace")
        clean = strip_comments(source)
        uniforms = parse_uniforms(source)
        checks += 1

        quality = uniforms.get(spec["quality"])
        _expect(quality is not None, f"{rel}: missing {spec['quality']}", errors)
        if quality:
            _expect(parse_items(quality["items"]) == QUALITY_ITEMS,
                    f"{rel}: Quality order must be {QUALITY_ITEMS!r}", errors)
            _expect(quality["type"] == "int" and quality["default"] == "1",
                    f"{rel}: Quality must be an int combo defaulting to Balanced", errors)
            _expect("EFX_Kernel_Quality" in clean and spec["quality"] in clean,
                    f"{rel}: Quality must use centralized EFX_Kernel_Quality", errors)
            checks += 3

        selector = uniforms.get(spec["selector"])
        _expect(selector is not None, f"{rel}: missing {spec['selector']}", errors)
        if selector:
            _expect(selector["label"] == spec["selector_label"],
                    f"{rel}: selector label must be {spec['selector_label']!r}", errors)
            expected_default = spec.get("selector_default", "0")
            _expect(selector["type"] == "int" and selector["default"] == expected_default,
                    f"{rel}: selector must be an int combo defaulting to {expected_default}", errors)
            _expect(parse_items(selector["items"]) == spec["selector_items"],
                    f"{rel}: selector order mismatch: {parse_items(selector['items'])!r}", errors)
            _expect(clean.count(spec["selector"]) >= 2,
                    f"{rel}: selector appears unconsumed", errors)
            checks += 4

        pass_names, raw_category_order = _technique_metadata(source, spec["technique"])
        _expect(pass_names == spec["passes"],
                f"{rel}: pass order mismatch; expected {spec['passes']!r}, got {pass_names!r}", errors)
        actual_categories = raw_category_order.split("\0") if raw_category_order else []
        _expect(actual_categories == spec["categories"],
                f"{rel}: category order mismatch; expected {spec['categories']!r}, got {actual_categories!r}", errors)
        checks += 2

        ui_key = "Reconstruction/" + spec["file"]
        ui_contract = contracts.get("effects", {}).get(ui_key)
        _expect(ui_contract is not None, f"{contract_path}: missing {ui_key}", errors)
        if ui_contract:
            _expect(ui_contract.get("categoryOrder") == spec["categories"],
                    f"{contract_path}: {ui_key} category order is stale", errors)
            for category, group in ui_contract.get("groups", {}).items():
                actual = [
                    info["label"] for info in uniforms.values()
                    if info["category"] == category and info["label"].strip()
                ]
                expected = list(group.get("primary", []))
                for section in group.get("sections", []):
                    expected.extend(section.get("controls", []))
                _expect(actual == expected,
                        f"{rel}: UI order for {category!r} differs from its contract; "
                        f"expected {expected!r}, got {actual!r}", errors)
                checks += 1

        for info in uniforms.values():
            if not info["label"].strip():
                continue
            tooltip = info["tooltip"]
            _expect(bool(tooltip.strip()),
                    f"{rel}: visible control {info['label']!r} has no tooltip", errors)
            _expect(len(tooltip) <= 150 or "\n" in tooltip,
                    f"{rel}: long tooltip for {info['label']!r} has no line breaks", errors)
            _expect(not re.search(r"\b(TODO|FIXME|revision\s*#?\s*\d+|previous\s+fix)\b", tooltip, re.I),
                    f"{rel}: tooltip for {info['label']!r} contains edit metadata", errors)
            checks += 3

        # Every visible, non-header control must be referenced by shader
        # logic beyond its declaration. This catches stale UI controls whose
        # implementation was removed while their settings remained exposed.
        for name, info in uniforms.items():
            if not info["label"].strip():
                continue
            if _read_ui_string(info["annotation"], "ui_type") == "radio":
                continue
            uses = len(re.findall(rf"\b{re.escape(name)}\b", clean))
            _expect(
                uses >= 2,
                f"{rel}: visible control {info['label']!r} is declared but never consumed",
                errors,
            )
            checks += 1

        # Reconstruction effects inherit the Framework's global depth range
        # and localize only the optional Debanding & Dithering override.
        override = spec["prefix"] + "OverrideDD"
        override_info = uniforms.get(override)
        _expect(
            override_info is not None
            and override_info["type"] == "bool"
            and override_info["default"].lower() == "false",
            f"{rel}: {override} must be a disabled-by-default bool",
            errors,
        )
        override_tooltip = (
            re.sub(r"\s+", " ", override_info["tooltip"].lower())
            if override_info is not None else ""
        )
        _expect(
            "active framework depth region" in override_tooltip
            and "full-screen framework settings apply" in override_tooltip,
            f"{rel}: local override tooltip must explain Framework-region scope and full-screen fallback",
            errors,
        )
        _expect(clean.count(override) >= 2,
                f"{rel}: {override} is not connected to its effect path", errors)
        _expect("EFX_Kernel_DebandDitherState" in clean,
                f"{rel}: missing shared Debanding & Dithering state resolution", errors)
        scoped_calls = extract_calls(clean, "EFX_Kernel_DebandDitherScoped")
        _expect(
            bool(scoped_calls) and any(
                args and re.search(r"\bregion\b", args[-1], re.I)
                for args in scoped_calls
            ),
            f"{rel}: local Debanding & Dithering must be scoped by the effect region",
            errors,
        )
        _expect(
            f"if ({override} || (" in clean,
            f"{rel}: local Debanding & Dithering must run only for an enabled override or diagnostic",
            errors,
        )
        _expect("EFX_Kernel_DepthState(false" in re.sub(r"\s+", "", clean),
                f"{rel}: Depth Buffer must inherit the Framework state, not a local override", errors)
        _expect(
            "EFX_Kernel_DepthGateD" in clean,
            f"{rel}: region composite must use the shared pre-sampled depth gate",
            errors,
        )
        allowed_overrides = {override}
        # Temporal Stabilization also exposes a narrowly scoped consumer-side
        # motion-confidence override; it does not replace the Framework provider.
        if key == "TemporalStabilization":
            allowed_overrides.add("EFX_TAA_OverrideMotion")
        other_overrides = {
            name for name in uniforms
            if name.startswith(spec["prefix"] + "Override") and name not in allowed_overrides
        }
        _expect(not other_overrides,
                f"{rel}: unexpected local overrides for structural reconstruction: {sorted(other_overrides)!r}",
                errors)
        checks += 8

        closure = audit_include_closure(root, path, errors)
        _expect(bool(closure), f"{rel}: dependency closure is empty", errors)
        checks += 1

    # Shared quality resolution must clamp local/global values into the
    # four concrete tiers and defer the Global selector to Framework quality.
    kernel_path = root / "Shaders/EchelonFX/Core/EchelonFX_Kernel.fxh"
    if kernel_path.is_file():
        kernel = strip_comments(kernel_path.read_text(encoding="utf-8", errors="replace"))
        body = function_body(kernel, "EFX_Kernel_Quality")
        normalized = re.sub(r"\s+", "", body)
        _expect("clamp(localQuality,0,EFX_QUALITY_GLOBAL)" in normalized,
                "EchelonFX_Kernel: local quality selector is not range-clamped", errors)
        _expect("clamp(frameworkActive?globalQuality:fallback,0,EFX_QUALITY_GLOBAL-1)" in normalized,
                "EchelonFX_Kernel: Global quality must resolve to Framework quality or fallback", errors)
        checks += 2
    else:
        errors.append("Shaders/EchelonFX/Core/EchelonFX_Kernel.fxh: missing shared kernel")

    # The Framework applies the shared DD systems once across the full screen;
    # effect-local applications are separately scoped by each effect region.
    framework_path = root / "Shaders/EchelonFX/Core/EchelonFX_Framework.fx"
    if framework_path.is_file():
        framework = framework_path.read_text(encoding="utf-8", errors="replace")
        framework_passes, _ = _technique_metadata(framework, "EchelonFX_Framework")
        framework_dd = function_body(framework, "EFX_Framework_DebandDitherPS")
        _expect(bool(framework_passes) and framework_passes[-1] == "DebandDither",
                "Framework: global Debanding & Dithering must remain the final full-screen pass", errors)
        _expect("EFX_Deband_Apply" in framework_dd and "EFX_Dither_Pattern" in framework_dd,
                "Framework: the full-screen pass must apply shared debanding before dithering", errors)
        checks += 2
    else:
        errors.append("Shaders/EchelonFX/Core/EchelonFX_Framework.fx: missing Framework source")

    # The scoped local processor must blend only inside the resolved effect
    # region; region zero is an exact passthrough and region one uses the full
    # processed value.
    scoped_body = function_body(kernel, "EFX_Kernel_DebandDitherScoped")
    scoped_normalized = re.sub(r"\s+", "", scoped_body)
    _expect(
        "saturate(activeRegion)" in scoped_body
        and "if(scope>0.0)" in scoped_normalized
        and "lerp(composite.rgb,processed.rgb,scope)" in scoped_normalized,
        "EchelonFX_Kernel: local Debanding & Dithering must be region-scoped", errors,
    )
    checks += 1

    # Implementation-specific invariants and numerical safety contracts.
    aa = (root / EFFECTS["SpatialAA"]["path"]).read_text(encoding="utf-8", errors="replace")
    aa_pixel = function_body(aa, "EFX_AA_Pixel")
    _expect(
        "EFX_AA_Implementation == 1" in aa_pixel
        and "colorRange" in aa_pixel
        and "EFX_AA_Implementation == 0 || EFX_AA_Implementation == 1" in aa_pixel
        and all(f"EFX_AA_Implementation == {index}" in aa_pixel for index in (2, 3, 4)),
        "SpatialAA: each selector must reach its intended edge/resolve path (Color Edge shares the basic resolve)", errors,
    )
    _expect("EFX_AA_Strength > 0.0 || debugMode == 6" in aa_pixel,
            "SpatialAA: Strength zero must bypass neighbor work except the edge diagnostic", errors)
    _expect(
        "if (aaActive && quality >= 2)" in aa_pixel
        and "quality >= 3" in aa_pixel
        and "quality != 0" in aa_pixel
        and "quality >= 1" in aa_pixel,
        "SpatialAA: quality tiers must reach progressively wider implementation paths", errors,
    )
    aa_smaa_edge = function_body(aa, "EFX_AA_SmaaEdgeWeight")
    aa_smaa_offset = function_body(aa, "EFX_AA_SmaaSubpixelOffset")
    _expect(
        "max(abs(lC - lW), abs(lC - lE))" in aa_smaa_edge
        and "max(abs(lC - lN), abs(lC - lS))" in aa_smaa_edge,
        "SpatialAA: SMAA-style edge detection must include center-to-neighbor contrast on both axes",
        errors,
    )
    _expect(
        "abs(lC - lN)" in aa_smaa_offset and "abs(lC - lS)" in aa_smaa_offset
        and "abs(lC - lE)" in aa_smaa_offset and "abs(lC - lW)" in aa_smaa_offset
        and "float sideMix = subpixelWeight * 0.5;" in aa_pixel
        and "float posShare = saturate(0.5 * (subpixelOffset + 1.0));" in aa_pixel
        and "float negShare = 1.0 - posShare;" in aa_pixel,
        "SpatialAA: SMAA-style subpixel blending must support both contrast polarities and symmetric edges",
        errors,
    )
    checks += 2
    aa_policy = resource_effects.get("Reconstruction/EchelonFX_SpatialAA.fx", {})
    aa_profiles = aa_policy.get("implementationProfiles", {})
    expected_aa_counts = {
        "Luma Edge AA": (4, 4, 8, 12),
        "Color Edge AA": (4, 4, 8, 12),
        "Soft Spatial AA": (4, 4, 8, 12),
        "Directional 8-Tap Resolve": (4, 8, 8, 8),
        "SMAA-Style Edge Detect": (4, 6, 8, 12),
    }
    _expect(
        all(
            tuple(aa_profiles.get(name, {}).get(tier, {}).get("neighborColorFetches")
                  for tier in ("Performance", "Balanced", "Quality", "Ultra")) == counts
            for name, counts in expected_aa_counts.items()
        ),
        "resource-policy: SpatialAA implementation sample schedules must match source branches", errors,
    )
    _expect(
        aa_policy.get("qualityProfiles", {}).get("Performance", {}).get("neighborColorFetches") == 4
        and aa_policy.get("qualityProfiles", {}).get("Balanced", {}).get("neighborColorFetches") == 4
        and aa_policy.get("qualityProfiles", {}).get("Quality", {}).get("neighborColorFetches") == 8
        and aa_policy.get("qualityProfiles", {}).get("Ultra", {}).get("neighborColorFetches") == 12,
        "resource-policy: SpatialAA default quality profile must match its Luma/Color/Soft schedule", errors,
    )
    aa_uniforms = parse_uniforms(aa)
    aa_quality_tip = aa_uniforms.get("EFX_AA_Quality", {}).get("tooltip", "").lower()
    _expect(
        "4/4/8/12" in aa_quality_tip and "0/2/4/8" in aa_quality_tip
        and "directional" in aa_quality_tip and "framework quality" in aa_quality_tip,
        "SpatialAA: Quality tooltip must describe implementation-specific sampling behavior", errors,
    )
    checks += 6

    dn = (root / EFFECTS["SpatialDenoiser"]["path"]).read_text(encoding="utf-8", errors="replace")
    dn_pixel = function_body(dn, "EFX_DN_Pixel")
    _expect(
        "EFX_DN_Implementation >= 0 && EFX_DN_Implementation <= 1" in dn_pixel
        and all(f"EFX_DN_Implementation == {index}" in dn_pixel for index in (1, 2, 3)),
        "SpatialDenoiser: bilateral, impulse and variance-guided branches must remain reachable", errors,
    )
    _expect(
        "relativeDepthDelta=abs(dc-neighborDepth)/max(dc,EFX_EPSILON)" in re.sub(r"\s+", "", dn_pixel),
        "SpatialDenoiser: impulse depth agreement must use the documented relative-depth metric",
        errors,
    )
    _expect(
        "secondMomentDelta-meanDelta*meanDelta" in re.sub(r"\s+", "", dn_pixel),
        "SpatialDenoiser: variance guidance must use center-relative moments", errors,
    )
    _expect(
        dn_pixel.count("if (quality >= 2)") >= 2
        and dn_pixel.count("if (quality >= 3)") >= 2,
        "SpatialDenoiser: Quality and Ultra must add their documented outer sample rings", errors,
    )
    dn_policy = resource_effects.get("Reconstruction/EchelonFX_SpatialDenoiser.fx", {})
    dn_profiles = dn_policy.get("implementationProfiles", {})
    expected_dn_counts = {
        "Cross-Bilateral 5-Tap": (5, 5, 5, 5),
        "Atrous-Inspired 9-Tap": (9, 9, 13, 17),
        "Impulse / Firefly Clamp": (5, 5, 5, 5),
        "Variance-Guided Adaptive Filter": (5, 5, 9, 13),
    }
    expected_dn_dilation = (1.0, 1.25, 2.0, 3.0)
    _expect(
        all(
            tuple(
                dn_profiles.get(name, {}).get(tier, {}).get("sampleDilation")
                for tier in ("Performance", "Balanced", "Quality", "Ultra")
            ) == expected_dn_dilation
            for name in expected_dn_counts
        ),
        "resource-policy: SpatialDenoiser implementation dilation must match Quality tiers", errors,
    )
    _expect(
        all(
            tuple(
                dn_profiles.get(name, {}).get(tier, {}).get("totalSamples",
                    dn_profiles.get(name, {}).get(tier, {}).get("momentSamples"))
                for tier in ("Performance", "Balanced", "Quality", "Ultra")
            ) == counts
            for name, counts in expected_dn_counts.items()
        ),
        "resource-policy: SpatialDenoiser implementation sample schedules must match source branches", errors,
    )
    dn_uniforms = parse_uniforms(dn)
    dn_quality_tip = dn_uniforms.get("EFX_DN_Quality", {}).get("tooltip", "").lower()
    _expect(
        "cross-bilateral and impulse remain 5-tap" in dn_quality_tip
        and "9/9/13/17" in dn_quality_tip
        and "5/5/9/13" in dn_quality_tip
        and "framework quality" in dn_quality_tip,
        "SpatialDenoiser: Quality tooltip must describe implementation-specific tap schedules", errors,
    )
    dn_moment_clamp = dn_uniforms.get("EFX_DN_MomentClamp")
    _expect(
        dn_moment_clamp is not None
        and dn_moment_clamp["type"] == "float"
        and dn_moment_clamp["default"] == "0.0"
        and "if (EFX_DN_MomentClamp > 0.0 && EFX_DN_Strength > 0.0)" in dn_pixel,
        "SpatialDenoiser: optional moment clamp must remain zero-disabled and strength-gated",
        errors,
    )
    dn_robust_depth = dn_uniforms.get("EFX_DN_DepthAgreementRobustness")
    dn_robust_tooltip = (
        re.sub(r"\s+", " ", dn_robust_depth["tooltip"]).lower()
        if dn_robust_depth else ""
    )
    dn_robust_guard = (
        "if (EFX_DN_Implementation == 2 && "
        "EFX_DN_DepthAgreementRobustness > 0.0)"
    )
    dn_robust_block = extract_braced_block(dn_pixel, dn_robust_guard)
    dn_compact_depth = re.sub(r"\s+", "", dn_pixel)
    _expect(
        dn_robust_depth is not None
        and dn_robust_depth["type"] == "float"
        and dn_robust_depth["default"] == "0.0"
        and "opposing edges cannot cancel" in dn_robust_tooltip
        and "no extra texture fetches" in dn_robust_tooltip
        and dn_robust_block
        and all(
            sampler not in dn_robust_block
            for sampler in ("EFX_SampleColor(", "EFX_SampleDepth(", "tex2D")
        )
        and dn_robust_guard in dn_pixel
        and "maxNeighborDepthDelta=max(max(abs(dc-dn),abs(dc-ds)),max(abs(dc-de),abs(dc-dw)))" in dn_compact_depth
        and "lerp(depthAgreement,robustAgreement,saturate(EFX_DN_DepthAgreementRobustness))" in dn_compact_depth,
        "SpatialDenoiser: robust impulse depth agreement must be zero-disabled, per-neighbor and fetch-free",
        errors,
    )
    checks += 1
    dn_compact = re.sub(r"\s+", "", dn_pixel)
    _expect(
        "edgeMin" not in dn_pixel and "edgeMax" not in dn_pixel
        and "rawRGB=lerp(src.rgb,neighborMean,adaptiveStrength*saturate(1.0-edgeMagnitude*3.0));" in dn_compact
        and "rawRGB=lerp(src.rgb,neighborMean,impulse*EFX_DN_Strength);" in dn_compact,
        "SpatialDenoiser: impulse and variance means must not pay for redundant extrema clamps",
        errors,
    )
    checks += 2
    checks += 8

    atr = (root / EFFECTS["AtrousDenoiser"]["path"]).read_text(encoding="utf-8", errors="replace")
    atr_uniforms = parse_uniforms(atr)
    final_strength = atr_uniforms.get("EFX_ATR_FinalIterationStrength")
    _expect(
        final_strength is not None and final_strength["type"] == "float"
        and final_strength["default"] == "0.0",
        "AtrousDenoiser: final refinement must be a float control disabled by default", errors,
    )
    depth_sigma = atr_uniforms.get("EFX_ATR_DepthSigma", {})
    depth_toggle = atr_uniforms.get("EFX_ATR_UseDepth", {})
    depth_sigma_tooltip = normalize_tooltip(depth_sigma.get("tooltip", ""))
    _expect(
        depth_sigma.get("label") == "Depth Edge Protection"
        and depth_toggle.get("label") == "Enable Depth-Aware Weighting"
        and "Requires Enable Depth-Aware Weighting" in depth_sigma_tooltip
        and "Enable Depth Edge Protection" not in depth_sigma_tooltip,
        "AtrousDenoiser: Depth Edge Protection tooltip must name its actual enabling control",
        errors,
    )
    checks += 1
    optional_atrous_defaults = {
        "EFX_ATR_FinalIterationStrength": ("float", "0.0"),
        "EFX_ATR_NormalAware": ("bool", "false"),
        "EFX_ATR_VarianceGuided": ("bool", "false"),
        "EFX_ATR_MomentClamp": ("float", "0.0"),
    }
    _expect(
        all(
            atr_uniforms.get(name) is not None
            and atr_uniforms[name]["type"] == expected_type
            and atr_uniforms[name]["default"].lower() == expected_default
            for name, (expected_type, expected_default) in optional_atrous_defaults.items()
        )
        and "EFX_ATR_NormalAware && EFX_ATR_NormalSigma > 0.0" in atr
        and "if (EFX_ATR_VarianceGuided && tapsNeeded)" in atr
        and "if (EFX_ATR_MomentClamp > 0.0 && EFX_ATR_Strength > 0.0)" in atr,
        "AtrousDenoiser: optional normal, variance, moment-clamp and final-iteration refinements must remain disabled by default and gated",
        errors,
    )
    checks += 1
    atr_resolve = function_body(atr, "EFX_ATR_ResolveImplementation")
    _expect(
        all(f"case {ui}: return {internal};" in atr_resolve for ui, internal in ((0, 1), (1, 0), (2, 2))),
        "AtrousDenoiser: selector order must map Conservative/Standard/Wide to 1/0/2",
        errors,
    )
    base_dilation = function_body(atr, "EFX_ATR_BaseDilation")
    _expect(
        "== 1) ? 0.75" in base_dilation and "== 2) ? 2.0" in base_dilation,
        "AtrousDenoiser: implementation IDs must map to 0.75/1/2 dilation bases",
        errors,
    )
    step1 = function_body(atr, "EFX_ATR_Step1")
    step2 = function_body(atr, "EFX_ATR_Step2")
    _expect(
        "const bool tapsNeeded = EFX_ATR_Strength > 0.0 || dbg == 6" in step1
        and "const bool tapsNeeded = EFX_ATR_Strength > 0.0 || dbg == 6" in step2
        and "normalDepthActive = duv && EFX_ATR_NormalAware && EFX_ATR_NormalSigma > 0.0" in step1
        and "normalDepthActive = duv && EFX_ATR_NormalAware && EFX_ATR_NormalSigma > 0.0" in step2
        and step1.count("if (tapsNeeded && (dv || normalDepthActive))") == 1
        and step2.count("if (tapsNeeded && (dv || normalDepthActive))") == 1,
        "AtrousDenoiser: only an active filter or edge diagnostic may request needed step-pass depth", errors,
    )
    atr_tap = function_body(atr, "EFX_ATR_AccumTap")
    _expect(
        "bool depthUsable, bool normalDepthActive" in strip_comments(atr)
        and "if (depthValid || normalDepthActive)" in atr_tap
        and "depthUsable && EFX_ATR_NormalAware" not in atr_tap,
        "AtrousDenoiser: neighbor depth taps must be fetched only for enabled depth consumers", errors,
    )
    _expect(atr.count("depthValid, depthUsable, atrNormalAwareOn,") == 3,
            "AtrousDenoiser: normal-depth demand must be hoisted and reused by all tap rings", errors)
    atr_output = function_body(atr, "EFX_ATR_Output")
    _expect(
        "EFX_ATR_BaseDilation() * 0.5" in step1
        and "EFX_ATR_FilterStep1(uv, EFX_ATR_BaseDilation()," in step2
        and "uv, EFX_ATR_BaseDilation() * 2.0, resolvedQuality" in atr_output,
        "AtrousDenoiser: full-resolution and half-resolution iterations must use 1x/2x/4x tap spacing", errors,
    )
    _expect(
        "if (gateNeedsDepth || (finalIterationActive && finalFilterNeedsDepth))" in atr_output
        and "EFX_ATR_FinalIterationStrength > 0.0" in atr_output
        and "EFX_ATR_Strength > 0.0 || debugMode == 6" in atr_output,
        "AtrousDenoiser: output depth sampling must serve only the region gate or enabled final iteration", errors,
    )
    _expect(
        "EFX_ATR_FinalIterationStrength" in atr_output and "finalIterationActive" in atr_output,
        "AtrousDenoiser: optional final iteration must be wired to its zero-disabled control", errors,
    )
    atr_filter = function_body(atr, "EFX_ATR_Filter")
    atr_tap = function_body(atr, "EFX_ATR_AccumTap")
    atr_filter_compact = re.sub(r"\s+", "", atr_filter)
    _expect(
        "lumaDeltaSum" in atr_tap and "lumaDeltaSecondMoment" in atr_tap
        and "secondMomentDelta-meanDelta*meanDelta" in atr_filter_compact,
        "AtrousDenoiser: variance guidance must accumulate center-relative moments", errors,
    )
    _expect(
        "if (quality >= 2)" in atr_filter and "if (quality >= 3)" in atr_filter
        and "EFX_ATR_Binomial4" in atr_filter and "EFX_ATR_Binomial6" in atr_filter
        and "floatkernel=(quality>=3)?(EFX_ATR_Binomial6(abs(x))*EFX_ATR_Binomial6(abs(y))/4096.0):(EFX_ATR_Binomial4(abs(x))*EFX_ATR_Binomial4(abs(y))/256.0);" in atr_filter_compact,
        "AtrousDenoiser: Quality and Ultra must use correctly normalized tier-specific coefficients in every binomial ring",
        errors,
    )
    atr_policy = resource_effects.get("Reconstruction/EchelonFX_AtrousDenoiser.fx", {})
    expected_final_taps = {
        "Performance": 8, "Balanced": 8, "Quality": 24, "Ultra": 48,
    }
    _expect(
        {
            tier: atr_policy.get("qualityProfiles", {}).get(tier, {}).get("finalIterationNeighborSamples")
            for tier in expected_final_taps
        } == expected_final_taps
        and "optional full-resolution 4x refinement" in atr_policy.get("notes", "").lower(),
        "resource-policy: Atrous must document optional refinement and quality-scaled tap counts", errors,
    )
    _expect(
        "float4centerSample=tex2Dlod" in atr_filter_compact
        and "centerSample.a" in atr_filter_compact,
        "AtrousDenoiser: disabled final iteration must preserve the previous pass's edge-response alpha", errors,
    )
    _expect(all(name in atr for name in ("EFX_ATR_Step1Tex", "EFX_ATR_Step2Tex"))
            and "pooled = true" in atr,
            "AtrousDenoiser: two pooled scratch targets must remain declared", errors)
    checks += 14

    taa = (root / EFFECTS["TemporalStabilization"]["path"]).read_text(encoding="utf-8", errors="replace")
    taa_resolve = function_body(taa, "EFX_TAA_Resolve")
    taa_output = function_body(taa, "EFX_TAA_Output")
    taa_history_depth_epoch = function_body(taa, "EFX_TAA_StoredHistoryDepthEpoch")
    taa_passes, _ = _technique_metadata(taa, "EchelonFX_TemporalStabilization")
    _expect(
        taa_passes == ["ResolveTemporal", "Output", "StoreColorHistory", "StoreDepthHistory"],
        "TemporalStabilization: Output must inspect prior-frame history before the current-frame stores",
        errors,
    )
    _expect(
        "EFX_TAA_DisocclusionRescue" in taa_output
        and "(debugMode == 9 || debugMode == 11)" in taa_output
        and "EFX_Motion_DilateNearest(uv, regionDepth)" in taa_output
        and "if (!regionDepthFetched)" in taa_output
        and taa_output.count("EFX_Motion_ReprojectionInFrame(uv, motion, previousUV)") == 2,
        "TemporalStabilization: Reprojected History and History Rejection diagnostics must share the resolve's optional nearest-depth rescue",
        errors,
    )
    _expect(
        "tex2D(EFX_TAA_HistoryDepthSampler, previousUV).rg" in taa_history_depth_epoch
        and "EFX_TAA_StoredHistoryDepthEpoch(previousUV)" in taa_output
        and taa_output.count("EFX_TAA_StoredHistoryDepthEpoch(previousUV)") == 2
        and "tex2D(EFX_TAA_HistoryDepthSampler, previousUV).rg" not in taa_output,
        "TemporalStabilization: both history diagnostics must share one previous-depth/epoch sampling helper",
        errors,
    )
    _expect(
        "EFX_TAA_PreviousTag()" in taa_output
        and "EFX_TAA_PreviousEpochTag()" in taa_output
        and "EFX_TAA_CurrentTag()" not in taa_output
        and "EFX_TAA_CurrentEpochTag()" not in taa_output
        and "EFX_TAA_HistoryBlend <= 0.0 && EFX_TAA_ShimmerReduction <= 0.0" in taa_output,
        "TemporalStabilization: history diagnostics must validate the same previous-frame color and epoch tags as Resolve",
        errors,
    )
    checks += 3
    _expect(
        "float3 overlapMask = step(tightenedHistoryMin, tightenedHistoryMax);" in taa_resolve
        and "historyMin = lerp(historyMin, tightenedHistoryMin, overlapMask);" in taa_resolve
        and "historyMax = lerp(historyMax, tightenedHistoryMax, overlapMask);" in taa_resolve,
        "TemporalStabilization: variance-clamp intersection must preserve ordered bounds",
        errors,
    )
    _expect(
        "secondMomentDelta-meanDelta*meanDelta" in re.sub(r"\s+", "", taa_resolve),
        "TemporalStabilization: adaptive feedback must use center-relative moments", errors,
    )
    _expect(
        all(f"if (quality >= {tier})" in taa_resolve for tier in (1, 2, 3)),
        "TemporalStabilization: Balanced, Quality and Ultra must widen history validation", errors,
    )
    taa_policy = resource_effects.get("Reconstruction/EchelonFX_TemporalStabilization.fx", {})
    expected_history_samples = {
        "Performance": 5, "Balanced": 9, "Quality": 13, "Ultra": 17,
    }
    _expect(
        {
            tier: taa_policy.get("qualityProfiles", {}).get(tier, {}).get("historyClampSamples")
            for tier in expected_history_samples
        } == expected_history_samples,
        "resource-policy: temporal history samples must match the shader's 5/9/13/17 ladder", errors,
    )
    clamp_declaration = taa_resolve.find("const float2 clampCenter")
    clamp_sample = taa_resolve.find("clampSeed = EFX_SampleColor(clampCenter).rgb;")
    _expect(
        "if (EFX_TAA_AlignedClamp)" in taa_resolve
        and 0 <= clamp_declaration < clamp_sample,
        "TemporalStabilization: clamp center must be declared before motion-aligned sampling", errors,
    )
    motion_override_start = taa_resolve.find("if (EFX_TAA_OverrideMotion && EFX_TAA_MotionConfidence > 0.0)")
    motion_override_end = taa_resolve.find("previousHistory = tex2D", motion_override_start)
    motion_override = taa_resolve[motion_override_start:motion_override_end] if motion_override_start >= 0 and motion_override_end > motion_override_start else ""
    motion_override_compact = re.sub(r"\s+", "", motion_override)
    taa_resolve_compact = re.sub(r"\s+", "", taa_resolve)
    _expect(
        "EFX_Kernel_DepthState(false,0,0.0,1.0,0.02" in motion_override_compact
        and "EFX_Kernel_DepthGateD(currentDepth,overrideDepthState,1.0)" in motion_override_compact
        and "EFX_TAA_OverrideMotion&&EFX_TAA_MotionConfidence>0.0" in motion_override_compact
        and "EFX_TAA_MotionConfidence>0.0&&overrideRegionActive)?EFX_TAA_MotionConfidence:-1.0;" in motion_override_compact
        and "if(confidenceThreshold>=0.0&&EFX_Motion_Confidence(motion)<confidenceThreshold)" in motion_override_compact,
        "TemporalStabilization: local motion confidence override must follow the active Framework depth region", errors,
    )
    _expect(
        "currentDepthFetched" in motion_override
        and "if(overrideRegionNeedsDepth&&!currentDepthFetched)" in motion_override_compact
        and taa_resolve_compact.count("if(!currentDepthFetched)") == 1,
        "TemporalStabilization: rescue, region gating and depth rejection must reuse one cached center-depth sample", errors,
    )
    velocity_accumulator = function_body(taa, "EFX_TAA_AccumulateVelocityNeighbor")
    velocity_clip_start = taa_output.find("if (EFX_TAA_FilteredVelocityClip > 0.0)")
    velocity_clip_end = taa_output.find("\n        float3 blurSum", velocity_clip_start)
    velocity_clip = taa_output[velocity_clip_start:velocity_clip_end] if velocity_clip_start >= 0 and velocity_clip_end > velocity_clip_start else ""
    _expect(
        "EFX_Motion_IsValid(sampleMotion)" in velocity_accumulator
        and "sampleMotion.b > 0.0" in velocity_accumulator
        and "valid ? min(minMotion, sampleMotion.rg)" in velocity_accumulator
        and "valid ? max(maxMotion, sampleMotion.rg)" in velocity_accumulator
        and "hasValidNeighbor = hasValidNeighbor || valid;" in velocity_accumulator
        and "if (" not in velocity_accumulator,
        "TemporalStabilization: velocity bounds must use valid, confident neighbor vectors only", errors,
    )
    _expect(
        velocity_clip.count("EFX_TAA_AccumulateVelocityNeighbor(") == 8
        and "float2 minMotion = 1.0e20.xx;" in velocity_clip
        and "float2 maxMotion = -1.0e20.xx;" in velocity_clip
        and "hasValidNeighbor ? minMotion : motion.rg" in velocity_clip
        and "hasValidNeighbor ? maxMotion : motion.rg" in velocity_clip
        and "clamp(motion.rg, minBound, maxBound)" in velocity_clip
        and "if (hasValidNeighbor)" not in velocity_clip
        and "minMotion = clippedMotion;" not in velocity_clip,
        "TemporalStabilization: Velocity Clip must constrain center against eight neighbors and preserve the all-invalid fallback", errors,
    )
    velocity_clip_uniform = parse_uniforms(taa).get("EFX_TAA_FilteredVelocityClip", {})
    _expect(
        velocity_clip_uniform.get("type") == "float"
        and velocity_clip_uniform.get("default") == "0.0"
        and "0 keeps the published vector" in velocity_clip_uniform.get("tooltip", "").lower(),
        "TemporalStabilization: Velocity Clip must be opt-in and retain the exact no-enhancement default", errors,
    )
    taa_uniforms = parse_uniforms(taa)
    optional_taa_defaults = {
        "EFX_TAA_CatmullStrength": ("float", "0.0"),
        "EFX_TAA_AdaptiveFeedback": ("float", "0.0"),
        "EFX_TAA_MotionDecay": ("float", "0.0"),
        "EFX_TAA_VarianceClamp": ("float", "0.0"),
        "EFX_TAA_AlignedClamp": ("bool", "false"),
        "EFX_TAA_DisocclusionRescue": ("bool", "false"),
    }
    _expect(
        all(
            taa_uniforms.get(name) is not None
            and taa_uniforms[name]["type"] == expected_type
            and taa_uniforms[name]["default"].lower() == expected_default
            for name, (expected_type, expected_default) in optional_taa_defaults.items()
        )
        and all(fragment in taa_resolve for fragment in (
            "if (EFX_TAA_CatmullStrength > 0.0)",
            "if (EFX_TAA_AdaptiveFeedback > 0.0)",
            "if (EFX_TAA_MotionDecay > 0.0)",
            "if (EFX_TAA_VarianceClamp > 0.0)",
            "if (EFX_TAA_AlignedClamp)",
            "if (EFX_TAA_DisocclusionRescue && !EFX_Motion_IsValid(motion) && temporalDepthUsable)",
        )),
        "TemporalStabilization: optional detail, feedback, decay, variance, alignment and rescue refinements must remain zero-disabled",
        errors,
    )
    checks += 1
    history_blend = taa_uniforms.get("EFX_TAA_HistoryBlend")
    history_blend_tip = (
        re.sub(r"\s+", " ", history_blend["tooltip"].lower())
        if history_blend is not None else ""
    )
    shimmer = taa_uniforms.get("EFX_TAA_ShimmerReduction")
    shimmer_tip = (
        re.sub(r"\s+", " ", shimmer["tooltip"].lower())
        if shimmer is not None else ""
    )
    _expect(
        shimmer is not None
        and shimmer["default"] == "0.25"
        and "base history contribution plus 0.12" in shimmer_tip
        and "0 disables it" in shimmer_tip,
        "TemporalStabilization: shimmer reduction tooltip must reference the base contribution and its zero-disabled behavior",
        errors,
    )
    use_depth = taa_uniforms.get("EFX_TAA_UseDepth")
    use_depth_tip = (
        re.sub(r"\s+", " ", use_depth["tooltip"].lower())
        if use_depth is not None else ""
    )
    taa_store_depth = function_body(taa, "EFX_TAA_StoreDepth")
    taa_store_depth_compact = re.sub(r"\s+", "", taa_store_depth)
    _expect(
        history_blend is not None
        and history_blend["label"] == "Base History Contribution"
        and "base fraction" in history_blend_tip
        and "shimmer reduction can raise it by up to 0.12" in history_blend_tip
        and "motion confidence" in history_blend_tip
        and "color/depth agreement" in history_blend_tip,
        "TemporalStabilization: history contribution tooltip must describe the optional shimmer boost",
        errors,
    )
    _expect(
        use_depth is not None
        and use_depth["type"] == "bool"
        and use_depth["default"].lower() == "true"
        and "off skips depth samples in the history store" in use_depth_tip
        and "keeps only the epoch tag" in use_depth_tip
        and "framework depth range may still sample depth" in use_depth_tip
        and "one usable-depth frame to re-prime the depth history" in use_depth_tip
        and "if(EFX_TAA_UseDepth){float4_sdFw0=EFX_Kernel_Texel(0);" in taa_store_depth_compact
        and "float4_sdFw1=EFX_Kernel_Texel(1);" in taa_store_depth_compact
        and "if(EFX_Kernel_DepthUsable(" in taa_store_depth_compact
        and "depth=EFX_SampleDepth(uv);" in taa_store_depth_compact
        and "returnfloat2(depth,EFX_TAA_CurrentEpochTag());" in taa_store_depth_compact,
        "TemporalStabilization: disabled depth rejection must skip the unused store sample while preserving epoch freshness",
        errors,
    )
    detail_recovery = taa_uniforms.get("EFX_TAA_CatmullStrength")
    detail_recovery_tip = (
        re.sub(r"\s+", " ", detail_recovery["tooltip"].lower())
        if detail_recovery is not None else ""
    )
    _expect(
        detail_recovery is not None
        and detail_recovery["type"] == "float"
        and detail_recovery["default"] == "0.0"
        and detail_recovery["label"] == "History Detail Recovery",
        "TemporalStabilization: history detail recovery must retain a zero-disabled preset-compatible control and accurate UI label",
        errors,
    )
    _expect(
        "bilinear" in detail_recovery_tip
        and "four enclosing" in detail_recovery_tip
        and "0 preserves bilinear history" in detail_recovery_tip
        and "noise or ringing" in detail_recovery_tip
        and "catmull-rom" not in detail_recovery_tip,
        "TemporalStabilization: history detail recovery tooltip must describe the actual four-texel detail correction",
        errors,
    )
    override_motion = taa_uniforms.get("EFX_TAA_OverrideMotion")
    confidence_uniform = taa_uniforms.get("EFX_TAA_MotionConfidence")
    _expect(
        override_motion is not None
        and override_motion["label"] == "Override Motion Confidence"
        and "local minimum-confidence gate" in override_motion["tooltip"].lower(),
        "TemporalStabilization: motion override label must describe its consumer-side confidence gate",
        errors,
    )
    # FX UI strings are often wrapped across adjacent quoted lines. Compare
    # normalized whitespace so harmless line breaks do not change the contract.
    override_motion_tooltip = (
        re.sub(r"\s+", " ", override_motion["tooltip"].lower())
        if override_motion is not None else ""
    )
    confidence_tooltip = (
        re.sub(r"\s+", " ", confidence_uniform["tooltip"].lower())
        if confidence_uniform is not None else ""
    )
    _expect(
        override_motion is not None and override_motion["type"] == "bool"
        and override_motion["default"].lower() == "false"
        and "active framework depth region" in override_motion_tooltip
        and confidence_uniform is not None and confidence_uniform["type"] == "float"
        and confidence_uniform["default"] == "0.5"
        and "active framework depth region" in confidence_tooltip,
        "TemporalStabilization: local motion override must be optional and its UI must describe regional scope", errors,
    )
    _expect(
        "provider publication and validity gates always remain in force" in override_motion_tooltip
        and "unpublished vectors cannot be restored" in override_motion_tooltip
        and "provider validity still applies" in confidence_tooltip,
        "TemporalStabilization: consumer confidence threshold must not imply it replaces provider publication", errors,
    )
    taa_output = function_body(taa, "EFX_TAA_Output")
    taa_output_compact = re.sub(r"\s+", "", taa_output)
    _expect(
        "float centerDepth = regionDepth;" in taa_output
        and "const float region = EFX_Kernel_DepthGateD(regionDepth, depthState, 1.0);" in taa_output,
        "TemporalStabilization: one pre-sampled region depth must serve the output mask and filtered blur",
        errors,
    )
    _expect(
        "if (gateNeedsDepth)" in taa_output
        and "if (filteredBlurActive && EFX_TAA_UseDepth && depthState.usable && !regionDepthFetched)" in taa_output,
        "TemporalStabilization: center-depth sampling must be limited to the region gate or active filtered blur",
        errors,
    )
    _expect(
        "const bool overrideRegionActive = region > 0.0;" in taa_output
        and "if(EFX_TAA_OverrideMotion&&EFX_TAA_MotionConfidence>0.0&&overrideRegionActive&&motionUsable" in taa_output_compact
        and "if(filteredBlurActive&&EFX_TAA_UseDepth&&depthState.usable&&!regionDepthFetched)" in taa_output_compact,
        "TemporalStabilization: motion blur and output consumers must apply the same regional confidence gate", errors,
    )
    _expect(
        "EFX_TAA_OutputMode == 1 && (region > 0.0 || debugMode == 2)" in taa_output
        and "EFX_TAA_OutputMode == 2" in taa_output
        and "(region > 0.0 || debugMode == 2)" in taa_output,
        "TemporalStabilization: motion blur and Velocity Clip must skip inactive regions while preserving full-screen Raw Effect diagnostics", errors,
    )
    output_debug11 = taa_output[taa_output.find("if (debugMode == 11)"):]
    debug_reprojection = output_debug11.find("EFX_Motion_ReprojectionInFrame(uv, motion, previousUV)")
    debug_confidence = output_debug11.find("if (EFX_TAA_OverrideMotion && EFX_TAA_MotionConfidence > 0.0")
    _expect(
        debug_reprojection >= 0 and debug_confidence > debug_reprojection
        and "if (previousUV.x <" not in output_debug11,
        "TemporalStabilization: rejection diagnostic must use shared in-frame reprojection before the regional confidence gate",
        errors,
    )
    _expect(
        all(name in taa for name in ("EFX_TAA_HistoryColor", "EFX_TAA_HistoryDepth", "EFX_TAA_Resolved"))
        and len(re.findall(r"pooled\s*=\s*false", taa)) == 3
        and re.search(r"texture2D\s+EFX_TAA_Resolved\s*<\s*pooled\s*=\s*false\s*;", taa) is not None,
        "TemporalStabilization: histories and resolve scratch must not alias pooled cross-effect resources",
        errors,
    )
    taa_texture_policy = resource_effects.get("Reconstruction/EchelonFX_TemporalStabilization.fx", {}).get("textures", [])
    taa_texture_pooling = {texture.get("name"): texture.get("pooled") for texture in taa_texture_policy}
    _expect(
        taa_texture_pooling.get("EFX_TAA_HistoryColor") is False
        and taa_texture_pooling.get("EFX_TAA_HistoryDepth") is False
        and taa_texture_pooling.get("EFX_TAA_Resolved") is False,
        "resource-policy: all TAA resources must avoid unsafe cross-effect descriptor aliasing",
        errors,
    )
    taa_texture_lifetimes = {
        texture.get("name"): (texture.get("firstPass"), texture.get("lastPass"))
        for texture in taa_texture_policy
    }
    _expect(
        taa_texture_lifetimes == {
            "EFX_TAA_HistoryColor": (0, 2),
            "EFX_TAA_HistoryDepth": (0, 3),
            "EFX_TAA_Resolved": (0, 2),
        },
        "resource-policy: TAA resource lifetimes must match Resolve -> Output -> StoreColor -> StoreDepth",
        errors,
    )
    checks += 21

    # Shared neighborhood moments are consumed only by optional variance and
    # output-clamp paths. Accumulate deltas from one center reference so HDR
    # second moments do not subtract two nearly equal large values.
    neighborhood_path = root / "Shaders/EchelonFX/Core/EchelonFX_Neighborhood.fxh"
    if neighborhood_path.is_file():
        neighborhood = strip_comments(neighborhood_path.read_text(encoding="utf-8", errors="replace"))
        moments = function_body(neighborhood, "EFX_NeighborhoodMoments")
        moments_compact = re.sub(r"\s+", "", moments)
        _expect(
            "constfloat3reference=tex2Dlod" in moments_compact
            and "float3delta=sampleColor-reference;" in moments_compact
            and "deltaSquaredSum+=delta*delta;" in moments_compact
            and "mean=reference+meanDelta;" in moments_compact
            and "variance=max(deltaSquaredSum*(1.0/9.0)-meanDelta*meanDelta,0.0.xxx);" in moments_compact
            and moments.count("tex2Dlod(") == 2,
            "Neighborhood: 3x3 moments must use center-relative variance with the original nine runtime fetches",
            errors,
        )
        checks += 1
    else:
        errors.append("Shaders/EchelonFX/Core/EchelonFX_Neighborhood.fxh: missing shared neighborhood core")

    # The four structural reconstruction effects inherit the Framework's
    # global depth range and do not expose local blending, grain or RT groups.
    # Temporal Stabilization's separate confidence control is consumer-side;
    # local DD remains the only region-scoped image post-process. The Framework
    # remains responsible for global full-screen DD.
    return checks, errors


def self_test() -> int:
    assertions = 0

    def ok(condition: bool, message: str) -> None:
        nonlocal assertions
        assertions += 1
        if not condition:
            raise AssertionError(message)

    fixture = r'''
uniform bool FX_OverrideDD < ui_category = "Debanding & Dithering";
    ui_label = "Override Debanding & Dithering";
    ui_tooltip = "First line.\n" "Second line.";
> = false;
uniform int FX_Quality < ui_label = "Quality";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip = "Quality tiers.";
> = 1;
// uniform int FX_Hidden < ui_label = "Fake"; > = 0;
float f(float x) { return x + 1.0; }
'''
    parsed = parse_uniforms(fixture)
    ok(parsed["FX_OverrideDD"]["default"] == "false", "bool default parsing")
    ok(parsed["FX_OverrideDD"]["tooltip"] == "First line.\nSecond line.", "joined tooltip parsing")
    ok(normalize_tooltip(parsed["FX_OverrideDD"]["tooltip"]) == "First line. Second line.",
       "tooltip normalization treats visual line breaks as whitespace")
    ok(parse_items(parsed["FX_Quality"]["items"]) == QUALITY_ITEMS, "combo item parsing")
    ok(parsed["FX_Quality"]["default"] == "1", "numeric default parsing")
    ok("FX_Hidden" not in parsed, "commented declaration ignored")
    ok(function_body(fixture, "f").strip() == "return x + 1.0;", "function body extraction")
    pixel_fixture = "float4 Pixel(float2 uv : TEXCOORD) : SV_Target { return float4(uv, 0.0, 1.0); }"
    ok("return float4(uv, 0.0, 1.0);" in function_body(pixel_fixture, "Pixel"),
       "pixel-shader body extraction with return semantic")
    nested_block_fixture = (
        "if (outer) { float value = 0.0; "
        "if (inner) { value += 2.0; } value += 1.0; }"
    )
    nested_block = extract_braced_block(nested_block_fixture, "if (outer)")
    ok("if (inner)" in nested_block and "value += 1.0;" in nested_block,
       "balanced block extraction preserves nested scopes")
    ok(extract_calls("g(a, h(b, c), d);", "g") == [["a", "h(b, c)", "d"]], "nested call parsing")
    ok(strip_comments('float a; // comment\nfloat b = "/* text */";').find("comment") < 0,
       "comment stripping preserves quoted source")
    ok(_read_ui_string('ui_items = "A\\0B\\0";', "ui_items") == "A\0B\0",
       "FX null separator decoding")
    ok(parse_items(_read_ui_string('ui_items = "A\\0B\\0";', "ui_items")) == ["A", "B"],
       "decoded selector entries")
    ok("Performance" in QUALITY_ITEMS and QUALITY_ITEMS[-1] == "Global",
       "quality tier endpoints")
    ok("debugMode >= 9 && debugMode <= 11" in EFFECTS["AtrousDenoiser"]["debug_dd"],
       "effect-specific shared DD diagnostic base")
    lo, hi, tight_lo, tight_hi = (0.2, 0.8, 0.9, 1.1)
    intersection_lo = max(lo, tight_lo)
    intersection_hi = min(hi, tight_hi)
    overlap = intersection_lo <= intersection_hi
    safe_lo, safe_hi = (intersection_lo, intersection_hi) if overlap else (lo, hi)
    ok(not overlap and safe_lo == lo and safe_hi == hi,
       "disjoint variance intersection falls back to the original ordered bounds")
    tight_lo, tight_hi = (0.4, 0.7)
    intersection_lo = max(lo, tight_lo)
    intersection_hi = min(hi, tight_hi)
    ok(intersection_lo <= intersection_hi and intersection_lo == 0.4 and intersection_hi == 0.7,
       "overlapping variance interval intersects component-wise")
    # Regression model for the shader's neighbor-only component clamp.
    def clip_velocity(center: tuple[float, float],
                      neighbors: list[tuple[float, float]],
                      strength: float) -> tuple[float, float]:
        if not neighbors:
            return center
        lo = tuple(min(v[i] for v in neighbors) for i in range(2))
        hi = tuple(max(v[i] for v in neighbors) for i in range(2))
        clipped = tuple(max(lo[i], min(center[i], hi[i])) for i in range(2))
        amount = min(max(strength, 0.0), 1.0)
        return tuple(center[i] + (clipped[i] - center[i]) * amount for i in range(2))

    center_motion = (2.0, -2.0)
    valid_neighbors = [(-0.4, 0.1), (0.6, -0.3), (0.2, -0.1)]
    clipped_motion = clip_velocity(center_motion, valid_neighbors, 1.0)
    ok(all(abs(clipped_motion[i] - (0.6, -0.3)[i]) < 1.0e-6 for i in range(2)),
       "velocity clip rejects a center outlier using neighbor-only bounds")
    ok(clip_velocity(center_motion, valid_neighbors, 0.0) == center_motion,
       "zero velocity clip strength preserves the published vector")
    ok(clip_velocity(center_motion, [], 1.0) == center_motion,
       "velocity clip preserves the published vector when all neighbors are invalid")

    # Model shader float arithmetic explicitly: raw E[x*x] - E[x]^2
    # loses the small local variance at HDR offsets, while center-relative
    # deltas preserve it at the same precision.
    def f32(value: float) -> float:
        return struct.unpack("<f", struct.pack("<f", value))[0]

    def raw_variance(values: list[float]) -> float:
        total = 0.0
        second_total = 0.0
        for value in values:
            sample = f32(value)
            total = f32(total + sample)
            second_total = f32(second_total + f32(sample * sample))
        mean_value = f32(total / float(len(values)))
        second_moment = f32(second_total / float(len(values)))
        return f32(second_moment - f32(mean_value * mean_value))

    def centered_variance(values: list[float], reference: float) -> float:
        delta_sum = 0.0
        delta_squared_sum = 0.0
        for value in values:
            delta = f32(f32(value) - f32(reference))
            delta_sum = f32(delta_sum + delta)
            delta_squared_sum = f32(delta_squared_sum + f32(delta * delta))
        mean_delta = f32(delta_sum / float(len(values)))
        second_moment_delta = f32(delta_squared_sum / float(len(values)))
        return f32(second_moment_delta - f32(mean_delta * mean_delta))

    hdr_values = [16384.0 + delta for delta in range(-4, 5)]
    ok(abs(raw_variance(hdr_values)) < 1.0e-6
       and abs(centered_variance(hdr_values, hdr_values[4]) - (20.0 / 3.0)) < 1.0e-5,
       "float32 center-relative moments retain HDR neighborhood variance when raw moments cancel")

    # The Ultra à-trous kernel is the normalized 2D outer product of the
    # order-6 binomial row. Its radius-2 ring must use the same row as the
    # inner and radius-3 rings (Quality alone uses the order-4 row there).
    ultra_row = [1, 6, 15, 20, 15, 6, 1]
    ultra_kernel_sum = sum(ultra_row[x] * ultra_row[y]
                           for y in range(7) for x in range(7))
    ultra_middle_ring_sum = sum(
        ultra_row[x] * ultra_row[y]
        for y in range(7) for x in range(7)
        if max(abs(x - 3), abs(y - 3)) == 2
    )
    ok(ultra_kernel_sum == 4096 and ultra_middle_ring_sum == 1344,
       "Ultra 7x7 binomial coefficients normalize across the shared middle ring")

    # SMAA-style edge response must include the center pixel, otherwise an
    # isolated bright/dark texel with matching opposing neighbors disappears.
    def smaa_edge_response(center: float, neighbors: list[float],
                           threshold: float) -> float:
        north, south, east, west = neighbors
        horizontal = max(abs(center - west), abs(center - east))
        vertical = max(abs(center - north), abs(center - south))
        local_range = max([center] + neighbors) - min([center] + neighbors)
        return min(max(max(horizontal, vertical) / max(threshold, local_range, 1.0e-6), 0.0), 1.0)

    def smaa_subpixel_offset(center: float, positive: float,
                             negative: float) -> float:
        positive_weight = abs(center - positive)
        negative_weight = abs(center - negative)
        total = positive_weight + negative_weight
        if total < 1.0e-6:
            return 0.0
        return (positive_weight - negative_weight) / total

    def smaa_blend_weights(edge: float, offset: float,
                           subpixel_mix: float) -> tuple[float, float, float]:
        side_mix = min(max(edge, 0.0), 1.0) * min(max(subpixel_mix, 0.0), 1.0) * 0.5
        positive_share = min(max(0.5 * (offset + 1.0), 0.0), 1.0)
        return 1.0 - side_mix, side_mix * positive_share, side_mix * (1.0 - positive_share)

    isolated_bright = smaa_edge_response(1.0, [0.0, 0.0, 0.0, 0.0], 0.06)
    isolated_dark = smaa_edge_response(0.0, [1.0, 1.0, 1.0, 1.0], 0.06)
    flat_edge = smaa_edge_response(0.4, [0.4, 0.4, 0.4, 0.4], 0.06)
    ok(isolated_bright > 0.99 and isolated_dark > 0.99,
       "SMAA-style center-aware edge detection catches isolated bright and dark texels")
    ok(flat_edge == 0.0, "SMAA-style edge detection leaves a flat neighborhood unchanged")
    symmetric_offset = smaa_subpixel_offset(1.0, 0.0, 0.0)
    symmetric_weights = smaa_blend_weights(1.0, symmetric_offset, 0.5)
    ok(symmetric_offset == 0.0 and symmetric_weights[1] > 0.0 and symmetric_weights[2] > 0.0,
       "SMAA-style symmetric edges distribute blend weight to both sides")
    ok(abs(sum(symmetric_weights) - 1.0) < 1.0e-6,
       "SMAA-style side weights remain normalized")
    ok(smaa_blend_weights(1.0, symmetric_offset, 0.0) == (1.0, 0.0, 0.0),
       "zero SMAA subpixel accuracy preserves the exact center sample")

    # The legacy mean-depth gate can miss opposing foreground/background
    # discontinuities. The optional robustness factor blends it toward the
    # maximum per-neighbor relative depth difference without changing zero.
    def impulse_depth_agreement(center: float, neighbors: list[float],
                                sigma: float, robustness: float) -> float:
        mean_depth = sum(neighbors) / float(len(neighbors))
        base_delta = abs(center - mean_depth) / max(center, 1.0e-6)
        base = 1.0 / (1.0 + base_delta * sigma)
        if robustness <= 0.0:
            return base
        worst_delta = max(abs(center - value) for value in neighbors) / max(center, 1.0e-6)
        robust = 1.0 / (1.0 + worst_delta * sigma)
        amount = min(max(robustness, 0.0), 1.0)
        return base + (robust - base) * amount

    opposing_depths = [0.25, 0.75, 0.5, 0.5]
    ok(abs(impulse_depth_agreement(0.5, opposing_depths, 48.0, 0.0) - 1.0) < 1.0e-6,
       "zero robust-depth control preserves the legacy mean-depth gate")
    ok(abs(impulse_depth_agreement(0.5, opposing_depths, 48.0, 1.0) - 0.04) < 1.0e-6,
       "robust-depth gate rejects opposing discontinuities that cancel in the mean")
    ok(abs(impulse_depth_agreement(0.5, opposing_depths, 48.0, 0.5) - 0.52) < 1.0e-6,
       "robust-depth control interpolates monotonically between legacy and max-delta gates")
    print(f"Reconstruction-family audit self-test: {assertions} checks passed")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        try:
            return self_test()
        except Exception as exc:
            print(f"SELF-TEST FAIL: {exc}", file=sys.stderr)
            return 1

    checks, errors = audit(args.root.resolve())
    if errors:
        for error in errors:
            print("FAIL: " + error, file=sys.stderr)
        print(f"Reconstruction-family audit: {len(errors)} failure(s) across {checks} checks", file=sys.stderr)
        return 1
    print(f"Reconstruction-family audit: {checks} checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
