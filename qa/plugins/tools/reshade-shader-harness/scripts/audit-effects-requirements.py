#!/usr/bin/env python3
"""Deterministic contract audit for the EchelonFX lighting/cinematic effect family.

This audit is intentionally independent of the older family-specific checks.
It pins the eight effect files, implementation/quality menu order, local
override defaults and shared-kernel routing, effect-region postprocessing,
tooltips, the Virtual Lights shaft contract, optional volumetric blocked-step
extinction, and recursive include closure.
It does not claim to replace shader compilation or GPU image validation.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path
from typing import Any

QUALITY_ITEMS = ["Performance", "Balanced", "Quality", "Ultra", "Global"]

EFFECTS: dict[str, dict[str, Any]] = {
    "AO": {
        "path": "Shaders/EchelonFX/Lighting/EchelonFX_AmbientOcclusion.fx",
        "implementation": [
            "Compact SSAO", "Horizon-Weighted SSAO", "Multi-Radius SSAO",
            "Depth-Bilateral AO", "Short-Range Contact AO", "Ground-Truth GTAO",
            "Thickness-Aware Bitmask GTAO", "Solid-Angle GTAO",
            "Multi-Layer GTAO", "HBAO+",
        ],
        "rt": [
            "Stochastic Contact Rays", "Long-Range Visibility Rays",
            "Exponential-March Contact Rays", "Hi-Z Visibility Rays",
            "Hemisphere Multi-Bounce Rays", "Temporal Contact Rays",
            "Temporal Hi-Z Visibility Rays",
        ],
        "stable_mappings": {
            "RTImplementation": [0, 1, 3, 4, 5, 2, 6],
        },
        "overrides": ["Blend", "Grain", "Depth", "RT", "AS", "Motion", "DD"],
    },
    "SSGI": {
        "path": "Shaders/EchelonFX/Lighting/EchelonFX_GlobalIllumination.fx",
        "implementation": [
            "Fast Neighborhood", "Depth-Weighted Gather", "Diffuse Color Bleed",
            "Edge-Aware Clamped Gather", "Multi-Scale Edge-Aware Indirect",
            "Light-Source Emitter Gather",
        ],
        "rt": [
            "Diffuse Rays", "Diffuse Rays + Hit Bounce",
            "Temporal Diffuse Rays", "Glossy VNDF Rays",
            "Two-Bounce Diffuse Path Tracing",
        ],
        "overrides": ["Blend", "Grain", "Depth", "RT", "AS", "Motion", "DD"],
    },
    "SSR": {
        "path": "Shaders/EchelonFX/Lighting/EchelonFX_Reflections.fx",
        "implementation": [
            "Linear Trace SSR", "Exponential Trace SSR", "Stochastic SSR",
            "Adaptive Thickness SSR", "Glossy Blend SSR", "Hi-Z Conservative SSR",
        ],
        "stable_mappings": {
            "Implementation": [2, 3, 0, 1, 4, 5],
        },
        "rt": None,
        "overrides": ["Blend", "Grain", "Depth", "AS", "Motion", "DD"],
    },
    "VL": {
        "path": "Shaders/EchelonFX/Lighting/EchelonFX_VirtualLights.fx",
        "implementation": None,
        "rt": [
            "Binary Occlusion Rays",
            "Standard Ray Tracing (Light-Shaft Occlusion)",
            "Volumetric Raymarching",
        ],
        "overrides": ["Blend", "Grain", "Depth", "RT", "AS", "Motion", "CA", "DD"],
    },
    "DOF": {
        "path": "Shaders/EchelonFX/Cinematic/EchelonFX_DepthOfField.fx",
        "implementation": [
            "Fast Defocus", "Foreground/Background Separated",
            "Soft Circle of Confusion", "Polygonal Bokeh",
            "Anamorphic Bokeh", "Physically-based Bokeh",
        ],
        "rt": None,
        "overrides": ["Blend", "Grain", "Depth", "CA", "DD"],
    },
    "AL": {
        "path": "Shaders/EchelonFX/Cinematic/EchelonFX_AdaptiveLens.fx",
        "implementation": None,
        "rt": None,
        "overrides": ["Blend", "Grain", "Depth", "CA", "DD"],
    },
    "Fog": {
        "path": "Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricFog.fx",
        "implementation": [
            "Distance Fog", "Homogeneous Fog", "Depth Band Fog", "Scattered Fog",
        ],
        "rt": [
            "Screen-Space Path March", "Exponential-Stride Path March",
            "Long-Range Scatter Rays", "Hybrid Screen-Space + Volumetric",
            "Volumetric Path Tracing",
        ],
        "stable_mappings": {
            "RTImplementation": [0, 1, 2, 4, 3],
        },
        "overrides": ["Blend", "Grain", "Depth", "RT", "AS", "Motion", "DD"],
    },
    "Dust": {
        "path": "Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricDust.fx",
        "implementation": [
            "Dust Haze", "Dust Motes", "Haze + Motes (Composite)",
        ],
        "rt": [
            "Screen-Space Path March", "Exponential-Stride Path March",
            "Long-Range Scatter Rays", "Hybrid Screen-Space + Volumetric",
            "Volumetric Path Tracing",
        ],
        "stable_mappings": {
            "RTImplementation": [0, 1, 2, 4, 3],
        },
        "overrides": ["Blend", "Grain", "Depth", "RT", "AS", "Motion", "DD"],
    },
}

FRAMEWORK = "Shaders/EchelonFX/Core/EchelonFX_Framework.fx"
KERNEL = "Shaders/EchelonFX/Core/EchelonFX_Kernel.fxh"
EXTERNAL_INCLUDES = {"reshade.fxh", "reshadeui.fxh"}


def strip_comments(source: str) -> str:
    """Remove comments while preserving quoted strings and source positions."""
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
    """Decode the FX string escapes used by ui_items and ui_tooltip."""
    return (value.replace(r"\0", "\0")
                 .replace(r"\n", "\n")
                 .replace(r"\r", "\r")
                 .replace(r"\"", '"')
                 .replace(r"\\", "\\"))


def read_ui_string(annotation: str, key: str) -> str | None:
    match = re.search(r"\b" + re.escape(key) + r'\s*=\s*"((?:\\.|[^"])*)"', annotation)
    return decode_fx_string(match.group(1)) if match else None


def parse_uniforms(source: str) -> dict[str, dict[str, str]]:
    """Read UI-annotated uniforms without crossing hidden declarations.

    Some source uniforms are metadata-only and end in ">;" with no initializer.
    The parser therefore locates the first unquoted closing bracket rather than
    using a non-greedy regular expression that can consume the next declaration.
    """
    clean = strip_comments(source)
    result: dict[str, dict[str, str]] = {}
    declaration = re.compile(
        r"\buniform\s+([A-Za-z_]\w*)\s+([A-Za-z_]\w*)\s*<"
    )
    position = 0
    while match := declaration.search(clean, position):
        kind, name = match.group(1), match.group(2)
        cursor = match.end()
        quoted = False
        escaped = False
        close = -1
        while cursor < len(clean):
            ch = clean[cursor]
            if quoted:
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == '"':
                    quoted = False
            elif ch == '"':
                quoted = True
            elif ch == '>':
                close = cursor
                break
            cursor += 1
        if close < 0:
            break

        value_start = close + 1
        while value_start < len(clean) and clean[value_start].isspace():
            value_start += 1
        if value_start >= len(clean) or clean[value_start] != '=':
            position = close + 1
            continue

        value_start += 1
        value_end = value_start
        quoted = False
        escaped = False
        while value_end < len(clean):
            ch = clean[value_end]
            if quoted:
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == '"':
                    quoted = False
            elif ch == '"':
                quoted = True
            elif ch == ';':
                break
            value_end += 1
        if value_end >= len(clean):
            break

        annotation = clean[match.end():close]
        result[name] = {
            "type": kind,
            "annotation": annotation,
            "default": clean[value_start:value_end].strip(),
            "label": read_ui_string(annotation, "ui_label") or "",
            "category": read_ui_string(annotation, "ui_category") or "",
            "items": read_ui_string(annotation, "ui_items") or "",
            "tooltip": read_tooltip(annotation),
        }
        position = value_end + 1
    return result

def read_tooltip(annotation: str) -> str:
    match = re.search(r"\bui_tooltip\s*=\s*((?:\"(?:\\.|[^\"])*\"\s*)+);", annotation)
    if not match:
        return ""
    strings = re.findall(r'"((?:\\.|[^"])*)"', match.group(1))
    return "".join(decode_fx_string(part) for part in strings)


def parse_items(raw: str) -> list[str]:
    return [part for part in raw.split("\0") if part]


def extract_calls(source: str, function_name: str) -> list[list[str]]:
    """Return balanced argument lists for calls to one function."""
    calls: list[list[str]] = []
    clean = strip_comments(source)
    for match in re.finditer(r"\b" + re.escape(function_name) + r"\s*\(", clean):
        open_at = clean.find("(", match.start(), match.end())
        depth = 1
        args: list[str] = []
        start = open_at + 1
        i = start
        while i < len(clean):
            ch = clean[i]
            if ch == '"':
                i += 1
                while i < len(clean) and clean[i] != '"':
                    if clean[i] == "\\":
                        i += 1
                    i += 1
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    args.append(clean[start:i].strip())
                    break
            elif ch == "," and depth == 1:
                args.append(clean[start:i].strip())
                start = i + 1
            i += 1
        if depth == 0:
            calls.append(args)
    return calls


def parse_default_number(value: str) -> float | None:
    try:
        return float(value.strip().rstrip("fF"))
    except ValueError:
        return None


def resolve_include(root: Path, parent: Path, include: str) -> Path | None:
    include = include.replace("\\", "/")
    if include.lower() in EXTERNAL_INCLUDES:
        return None
    candidates = [
        parent / include,
        root / include,
        root / "Shaders/EchelonFX" / include,
        root / "Shaders/EchelonFX/Core" / include,
        root / "Shaders/EchelonFX/Lighting" / include,
        root / "Shaders/EchelonFX/Cinematic" / include,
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
        if path in visited:
            return
        if path in active:
            errors.append(f"{path.relative_to(root)}: include cycle")
            return
        active.add(path)
        visited.add(path)
        source = strip_comments(path.read_text(encoding="utf-8", errors="replace"))
        for include in re.findall(r'^\s*#\s*include\s*[<"]([^">]+)[">]', source, re.M):
            target = resolve_include(root, path.parent, include)
            if target is None:
                if include.lower() not in EXTERNAL_INCLUDES:
                    errors.append(f"{path.relative_to(root)}: unresolved include {include!r}")
                continue
            visit(target)
        active.remove(path)

    visit(entry)
    return visited


def check_selector(
    path: str,
    source: str,
    uniforms: dict[str, dict[str, str]],
    selector: str,
    expected_items: list[str] | None,
    errors: list[str],
) -> None:
    if expected_items is None:
        if selector in uniforms:
            errors.append(f"{path}: unexpected {selector} selector (the effect has no Implementation control)")
        return
    info = uniforms.get(selector)
    if info is None:
        errors.append(f"{path}: missing {selector} selector")
        return
    actual = parse_items(info["items"])
    if actual != expected_items:
        errors.append(
            f"{path}: {selector} order mismatch; expected {expected_items!r}, got {actual!r}"
        )
    if info["label"] != "Implementation":
        errors.append(f"{path}: {selector} should be labelled 'Implementation'")
    if len(actual) != len(set(actual)):
        errors.append(f"{path}: {selector} has duplicate UI items")
    if info["type"] != "int" or parse_default_number(info["default"]) != 0:
        errors.append(f"{path}: {selector} must be an int combo defaulting to item 0")
    if source.count(selector) < 2:
        errors.append(f"{path}: {selector} is declared but not consumed by shader logic")


def parse_stable_mapping(source: str, selector: str) -> dict[str, Any] | None:
    """Read a UI selector's explicit translation to legacy shader IDs.

    Stable adapters preserve ranked UI order while allowing internal
    implementation IDs to remain compatible with existing shader branches.
    """
    function_name = selector + "_Stable"
    match = re.search(
        r"\bint\s+" + re.escape(function_name) + r"\s*\(\s*\)\s*\{",
        source,
    )
    if match is None:
        return None

    open_brace = source.find("{", match.start(), match.end())
    depth = 0
    quoted = False
    escaped = False
    close_brace = -1
    for index in range(open_brace, len(source)):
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
        elif char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                close_brace = index
                break
    if close_brace < 0:
        return None

    body = source[open_brace + 1:close_brace]
    pairs = [
        (int(selected), int(internal))
        for selected, internal in re.findall(
            r"\bcase\s+(\d+)\s*:\s*return\s+(\d+)\s*;", body
        )
    ]
    macro = re.search(
        r"(?m)^\s*#\s*define\s+" + re.escape(selector)
        + r"\s+" + re.escape(function_name) + r"\s*\(\s*\)\s*$",
        source,
    )
    return {
        "pairs": pairs,
        "selects_ui_value": re.search(
            r"\bconst\s+int\s+selected\s*=\s*"
            + re.escape(selector) + r"\s*;",
            body,
        ) is not None,
        "has_safe_fallback": re.search(
            r"\bdefault\s*:\s*return\s+selected\s*;", body
        ) is not None,
        "macro_routes_selector": macro is not None,
    }


def check_stable_mapping(
    path: str,
    source: str,
    selector: str,
    expected: list[int],
    errors: list[str],
) -> None:
    mapping = parse_stable_mapping(source, selector)
    if mapping is None:
        errors.append(f"{path}: missing {selector}_Stable compatibility adapter")
        return
    expected_pairs = list(enumerate(expected))
    if mapping["pairs"] != expected_pairs:
        errors.append(
            f"{path}: {selector}_Stable mapping mismatch; "
            f"expected {expected_pairs!r}, got {mapping['pairs']!r}"
        )
    if not mapping["selects_ui_value"]:
        errors.append(f"{path}: {selector}_Stable must translate the selected UI value")
    if not mapping["has_safe_fallback"]:
        errors.append(f"{path}: {selector}_Stable must safely pass through unknown stored values")
    if not mapping["macro_routes_selector"]:
        errors.append(f"{path}: {selector} is not routed through {selector}_Stable")


def audit_effect(root: Path, code: str, spec: dict[str, Any], errors: list[str]) -> tuple[int, int]:
    rel = spec["path"]
    file_path = root / rel
    if not file_path.is_file():
        errors.append(f"{rel}: missing required effect source")
        return 0, 0
    source = file_path.read_text(encoding="utf-8", errors="replace")
    clean = strip_comments(source)
    uniforms = parse_uniforms(source)
    prefix = "EFX_" + code

    quality_name = prefix + "_Quality"
    quality = uniforms.get(quality_name)
    if quality is None:
        errors.append(f"{rel}: missing {quality_name}")
    else:
        if parse_items(quality["items"]) != QUALITY_ITEMS:
            errors.append(f"{rel}: Quality tiers must be Performance, Balanced, Quality, Ultra, Global in that order")
        if quality["type"] != "int" or parse_default_number(quality["default"]) != 1:
            errors.append(f"{rel}: Quality must default to Balanced (index 1)")
        if not re.search(r"\bEFX_Kernel_Quality\s*\(\s*" + re.escape(quality_name) + r"\b", clean):
            errors.append(f"{rel}: Quality does not resolve through centralized EFX_Kernel_Quality")

    check_selector(rel, clean, uniforms, prefix + "_Implementation", spec["implementation"], errors)
    check_selector(rel, clean, uniforms, prefix + "_RTImplementation", spec["rt"], errors)

    if code == "Dust":
        # The solid procedural volume is the default; the optional atlas is
        # a stylized mask and must not punch holes through ordinary motes.
        mote_defaults = {
            "EFX_Dust_Mote_Size": 2.0,
            "EFX_Dust_Mote_NearSize": 0.85,
            "EFX_Dust_Mote_RadiusMin": 0.22,
            "EFX_Dust_Mote_RadiusVar": 0.12,
        }
        for name, expected in mote_defaults.items():
            info = uniforms.get(name)
            if info is None or parse_default_number(info["default"]) != expected:
                errors.append(f"{rel}: {name} must retain the tuned solid-mote default {expected:g}")
        sprite_texture = uniforms.get("EFX_Dust_Mote_UseSpriteTexture")
        if sprite_texture is None or sprite_texture["type"] != "bool" or sprite_texture["default"].lower() != "false":
            errors.append(f"{rel}: optional sprite-atlas masking must be disabled by default to preserve solid 3D mote coverage")
        mote_density = shader_function_body(clean, "EFX_Dust_MoteDensity")
        if "const float3 scaledDelta = float3(" not in mote_density or "length(scaledDelta)" not in mote_density:
            errors.append(f"{rel}: mote coverage must continue to use the continuous 3D particle volume rather than a screen-space point mask")
    for suffix, expected_mapping in spec.get("stable_mappings", {}).items():
        check_stable_mapping(
            rel, clean, prefix + "_" + suffix, expected_mapping, errors
        )

    expected_override_names = {prefix + "_Override" + suffix for suffix in spec["overrides"]}
    actual_override_names = {
        name for name in uniforms if name.startswith(prefix + "_Override")
    }
    if actual_override_names != expected_override_names:
        errors.append(
            f"{rel}: local override set mismatch; missing={sorted(expected_override_names - actual_override_names)}, "
            f"unexpected={sorted(actual_override_names - expected_override_names)}"
        )

    resolver_by_suffix = {
        "Blend": ["EFX_Kernel_PickI", "EFX_Kernel_PickF"],
        "Grain": ["EFX_Kernel_GrainState", "EFX_Kernel_FilmGrainDelta"],
        "Depth": ["EFX_Kernel_DepthState"],
        "RT": ["EFX_Kernel_RTState"],
        "AS": ["EFX_Kernel_AdaptiveSamplingState"],
        "Motion": [],
        "CA": [],
        "DD": ["EFX_Kernel_DebandDitherState", "EFX_Kernel_DebandDitherScoped"],
    }
    for suffix in spec["overrides"]:
        name = prefix + "_Override" + suffix
        info = uniforms.get(name)
        if info is None:
            continue
        if info["type"] != "bool" or info["default"].lower() != "false":
            errors.append(f"{rel}: {name} must be a bool defaulting to false")
        if len(re.findall(r"\b" + re.escape(name) + r"\b", clean)) < 2:
            errors.append(f"{rel}: {name} appears unused or is not routed through its effect path")
        for resolver in resolver_by_suffix[suffix]:
            if resolver not in clean:
                errors.append(f"{rel}: {name} is not routed through {resolver}")

    # Every effect owns one regional composite. Film-grain synthesis receives
    # the already-resolved effect-presence factor so local grain cannot leak
    # outside pixels where that effect contributes.
    grain_calls = extract_calls(clean, "EFX_Kernel_FilmGrainDelta")
    if not grain_calls or not any(
        any(re.search(r"\b(grainPresence|compositeWeight)\b", arg) for arg in args)
        for args in grain_calls
    ):
        errors.append(f"{rel}: local grain must be scoped by effect contribution/presence")
    if "EFX_Kernel_GrainState" not in clean or "_OverrideGrain" not in clean:
        errors.append(f"{rel}: local grain state/override contract is incomplete")

    # The override-enabled DD path must use the shared scoped helper, with a
    # region/presence/scope argument. The override-off path is intentionally
    # absent from normal composite output: Framework applies global DD once
    # as a full-screen pass.
    dd_calls = extract_calls(clean, "EFX_Kernel_DebandDitherScoped")
    if not dd_calls:
        errors.append(f"{rel}: local DD must use EFX_Kernel_DebandDitherScoped")
    elif not any(
        args and re.search(r"\b(region|presence|scope|ddScope|dofPresence|aoPresence|giPresence|lightPresence|fogPresence|dustPresence|compositeWeight)\b",
                           args[-1], re.I)
        for args in dd_calls
    ):
        errors.append(f"{rel}: scoped DD call lacks an effect-region/presence argument")
    if "if (" not in clean and "if(" not in clean:
        errors.append(f"{rel}: expected guarded local override paths")

    blend_calls = extract_calls(clean, "EFX_CompositeMasked")
    if not blend_calls or not any(
        any(re.search(r"\b(effectiveRegion|region|compositeWeight)\b", arg) for arg in args)
        for args in blend_calls
    ):
        errors.append(f"{rel}: final composite is not region-masked")

    # Local depth, RT and adaptive sampling must be resolved by shared state
    # helpers; this prevents each effect from maintaining a divergent copy.
    if "EFX_Kernel_DepthState" not in clean or not re.search(r"\bEFX_Kernel_DepthGateD?\s*\(", clean):
        errors.append(f"{rel}: depth settings are not resolved through the shared depth contract")
    for suffix, helper in (("RT", "EFX_Kernel_RTState"), ("AS", "EFX_Kernel_AdaptiveSamplingState")):
        if suffix in spec["overrides"] and helper not in clean:
            errors.append(f"{rel}: missing shared {helper} resolution")

    # Every visible control has a tooltip. Long strings must contain explicit
    # line breaks so ReShade's fixed-width UI does not clip them; stale edit-log
    # metadata and TODO markers do not belong in user-facing descriptions.
    tooltip_count = 0
    for info in uniforms.values():
        if not info["label"]:
            continue
        tooltip = info["tooltip"]
        if not tooltip.strip():
            errors.append(f"{rel}: UI control {info['label']!r} has no tooltip")
            continue
        tooltip_count += 1
        if len(tooltip) > 150 and "\n" not in tooltip:
            errors.append(f"{rel}: tooltip for {info['label']!r} is long but has no line breaks")
        if re.search(r"\b(TODO|FIXME|revision\s*#?\s*\d+|previous\s+fix)\b", tooltip, re.I):
            errors.append(f"{rel}: tooltip for {info['label']!r} contains obsolete edit metadata")

    closure = audit_include_closure(root, file_path, errors)
    return tooltip_count, len(closure)


def audit_kernel_contract(root: Path, errors: list[str]) -> None:
    kernel_path = root / KERNEL
    framework_path = root / FRAMEWORK
    if not kernel_path.is_file():
        errors.append(f"{KERNEL}: missing shared kernel")
        return
    if not framework_path.is_file():
        errors.append(f"{FRAMEWORK}: missing global framework")
        return
    kernel = strip_comments(kernel_path.read_text(encoding="utf-8", errors="replace"))
    framework = strip_comments(framework_path.read_text(encoding="utf-8", errors="replace"))
    filmgrain_path = root / "Shaders/EchelonFX/Core/EchelonFX_FilmGrain.fxh"
    if not filmgrain_path.is_file():
        errors.append("Shaders/EchelonFX/Core/EchelonFX_FilmGrain.fxh: missing shared film-grain implementation")
        return
    filmgrain = strip_comments(filmgrain_path.read_text(encoding="utf-8", errors="replace"))

    required_kernel_fragments = [
        "useLocal ? localValue : (frameworkActive ? globalValue : fallback)",
        "frameworkActive ? globalValue : fallback",
        "EFX_Kernel_Quality",
        "EFX_Kernel_DepthState",
        "EFX_Kernel_GrainState",
        "EFX_Kernel_DebandDitherState",
        "EFX_Kernel_DebandDitherScoped",
    ]
    for fragment in required_kernel_fragments:
        if fragment not in kernel:
            errors.append(f"{KERNEL}: shared local/global fallback contract missing {fragment!r}")
    for label in (
        "Blend Mode", "Enable Film Grain", "Depth Buffer",
        "Ray Tracing", "Adaptive Sampling", "Motion Vectors",
        "Chromatic Aberration", "Debanding & Dithering",
    ):
        if label.lower() not in framework.lower():
            errors.append(f"{FRAMEWORK}: missing full-screen global control group/label {label!r}")

    # A local grain override is a no-op when disabled or outside its active
    # region; the Framework retains responsibility for global full-screen grain.
    if "EFX_Kernel_FilmGrainDelta" not in filmgrain:
        errors.append("Shaders/EchelonFX/Core/EchelonFX_FilmGrain.fxh: missing EFX_Kernel_FilmGrainDelta")
    grain_early_out = re.search(r"if\s*\(\s*!overrideGrain[^)]*presence\s*<=\s*0\.0", filmgrain)
    grain_guarded_output = (
        "float3 delta = 0.0.xxx;" in filmgrain
        and (
            re.search(
                r"if\s*\(\s*overrideGrain\s*&&\s*debugMode\s*<\s*6\s*&&\s*(?:presence\s*>\s*0\.0|!\s*\(\s*presence\s*<=\s*0\.0\s*\))\s*\)",
                filmgrain,
            ) is not None
            # Split form: the uniform gate ([branch]-guarded override/
            # diagnostic terms) carries the dispatch skip and the per-pixel
            # presence check stays predicated inside.
            or ("[branch] if (overrideGrain && debugMode < 6)" in filmgrain
                and "if (!(presence <= 0.0))" in filmgrain)
        )
        and "delta *= saturate(presence);" in filmgrain
        and "return delta;" in filmgrain
    )
    if not (grain_early_out or grain_guarded_output):
        errors.append("Shaders/EchelonFX/Core/EchelonFX_FilmGrain.fxh: FilmGrainDelta must return zero without sampling when local override/presence is inactive")


def audit_virtual_light_shafts(root: Path, errors: list[str]) -> None:
    rel = EFFECTS["VL"]["path"]
    path = root / rel
    if not path.is_file():
        return
    source = strip_comments(path.read_text(encoding="utf-8", errors="replace"))
    if re.search(r"Enable\s+Light\s+Shafts", source, re.I):
        errors.append(f"{rel}: obsolete independent Enable Light Shafts control must not exist")
    uniforms = parse_uniforms(source)
    shaft_uniforms = {
        name: info for name, info in uniforms.items()
        if "ShaftsIntensity" in name
    }
    if len(shaft_uniforms) != 3:
        errors.append(f"{rel}: expected exactly three per-light Shaft Intensity controls; found {len(shaft_uniforms)}")
    for name, info in shaft_uniforms.items():
        if info["label"] != "Shaft Intensity" or parse_default_number(info["default"]) != 0.0:
            errors.append(f"{rel}: {name} must be labelled Shaft Intensity and default to 0")
    match = re.search(r"const\s+bool\s+anyShafts\s*=\s*([\s\S]*?);", source)
    if not match or not re.search(r"ShaftsIntensity\s*>\s*0\.0", match.group(1)):
        errors.append(f"{rel}: shaft work is not gated by Shaft Intensity > 0")
    elif not all(
        f"EFX_VL_Light{slot}ShaftsTrackingStrength > 0.0" in match.group(1)
        for slot in (1, 2, 3)
    ):
        errors.append(f"{rel}: shaft work must also bypass when independent Tracking Strength is zero")
    elif any(f"EFX_VL_Light{slot}Intensity" in match.group(1) for slot in (1, 2, 3)):
        errors.append(f"{rel}: shaft activation must not depend on the main per-light Intensity")
    shaft_source_start = source.find("float3 EFX_VL_SampleShaftSourceForLight(")
    shaft_source_end = source.find("\n}", shaft_source_start)
    shaft_source = source[shaft_source_start:shaft_source_end] if shaft_source_start >= 0 and shaft_source_end > shaft_source_start else ""
    if ("float3 result = 0.0.xxx;" not in shaft_source
            or "if (enable && shaftsIntensity > 0.0 && trackingStrength > 0.0)" not in shaft_source
            or "result = EFX_VL_LightShaftSource(" not in shaft_source
            or "basePosition, 1.0" not in shaft_source
            or "EFX_VL_Light1Intensity" in shaft_source
            or "EFX_VL_Light2Intensity" in shaft_source
            or "EFX_VL_Light3Intensity" in shaft_source):
        errors.append(f"{rel}: shaft source must initialize to zero and sample only when enabled with positive Shaft Intensity and Tracking Strength")




def audit_adaptive_lens_pass_architecture(root: Path, errors: list[str]) -> None:
    """Protect the existing exact/region-safe Adaptive Lens filter topology.

    The dirt chain is iterative and thresholded at every axis stage, so it is
    not a linear convolution that can be replaced by one wider Gaussian.
    The flare chain already uses bilinear tap pairing on a separable Gaussian.
    Vignette transmission is evaluated in the final composite, not a separate
    full-screen image pass.
    """
    rel = EFFECTS["AL"]["path"]
    path = root / rel
    if not path.is_file():
        errors.append(f"{rel}: missing Adaptive Lens source")
        return

    clean = strip_comments(path.read_text(encoding="utf-8", errors="replace"))
    pass_names = re.findall(r"\bpass\s+([A-Za-z_]\w*)\s*\{", clean)
    expected_dirt = ["AmbientDirtBrightPass"] + [
        name for iteration in range(1, 13)
        for name in (f"AmbientDirtH{iteration}", f"AmbientDirtV{iteration}")
    ]
    dirt_start = next(
        (index for index in range(len(pass_names) - len(expected_dirt) + 1)
         if pass_names[index:index + len(expected_dirt)] == expected_dirt),
        None,
    )
    if dirt_start is None:
        errors.append(f"{rel}: ambient dirt must retain the bright-pass and twelve ordered H/V ping-pong iterations")
    # The anamorphic kernel table pass bakes the uniform streak tap/weight grid
    # once per frame; it must sit between the source pass and the streak pass
    # that point-samples the table.
    expected_anam = ["AnamorphicSource", "AnamorphicKernelTable", "AnamorphicStreak"]
    anam_start = next(
        (index for index in range(len(pass_names) - len(expected_anam) + 1)
         if pass_names[index:index + len(expected_anam)] == expected_anam),
        None,
    )
    if anam_start is None:
        errors.append(f"{rel}: the anamorphic kernel-table bake must sit between AnamorphicSource and AnamorphicStreak")
    if len(pass_names) != 41 or pass_names[-1:] != ["AdaptiveLens"]:
        errors.append(f"{rel}: unexpected Adaptive Lens technique pass topology ({len(pass_names)} passes)")

    def pass_body(name: str) -> str:
        match = re.search(
            r"\bpass\s+" + re.escape(name) + r"\s*\{([^{}]*)\}",
            clean,
        )
        return match.group(1) if match else ""

    for texture_name in ("EFX_AL_AlInTex", "EFX_AL_AlOutTex"):
        texture = re.search(
            r"\btexture\s+" + re.escape(texture_name)
            + r"\s*<([^>]*)>\s*\{([^}]*)\}",
            clean,
        )
        if not texture:
            errors.append(f"{rel}: missing pooled ambient-dirt scratch texture {texture_name}")
            continue
        annotations, descriptor = texture.groups()
        if (
            not re.search(r"\bpooled\s*=\s*true\b", annotations)
            or not re.search(r"\bWidth\s*=\s*BUFFER_WIDTH\s*/\s*16\b", descriptor)
            or not re.search(r"\bHeight\s*=\s*BUFFER_HEIGHT\s*/\s*16\b", descriptor)
            or not re.search(r"\bFormat\s*=\s*RGBA32F\b", descriptor)
        ):
            errors.append(f"{rel}: {texture_name} must remain pooled 1/16-resolution RGBA32F scratch")

    for iteration in range(1, 13):
        for axis, shader, target in (
            ("H", "EFX_AL_AlHGB", "EFX_AL_AlOutTex"),
            ("V", "EFX_AL_AlVGB", "EFX_AL_AlInTex"),
        ):
            name = f"AmbientDirt{axis}{iteration}"
            body = pass_body(name)
            if not body:
                errors.append(f"{rel}: missing {name} pass")
                continue
            if (
                f"PixelShader = {shader};" not in body
                or f"RenderTarget = {target};" not in body
            ):
                errors.append(f"{rel}: {name} must preserve the H/V scratch ping-pong mapping")

    for function_name, sampler in (
        ("EFX_AL_AlHGB", "EFX_AL_AlInSampler"),
        ("EFX_AL_AlVGB", "EFX_AL_AlOutSampler"),
    ):
        body = shader_function_body(clean, function_name)
        fetch_count = len(re.findall(r"\btex2D\s*\(\s*" + sampler + r"\b", body))
        gate_expression = (
            "max(hgb.rgb - EFX_AL_AmbientDirtGate, 0.0)"
            if function_name == "EFX_AL_AlHGB"
            else "max(vgb.rgb - EFX_AL_AmbientDirtGate, 0.0)"
        )
        if (
            not body
            or fetch_count != 9
            or gate_expression not in body
            or "sampleOffsets[5]" not in body
            or "sampleWeights[5]" not in body
            or "stepMult = 1.08" not in body
            or "EFX_AL_AmbientDirtLightInt <= 0.0 && debugMode != 7" not in body
        ):
            errors.append(
                f"{rel}: {function_name} must retain its gated 9-tap axis kernel and zero-work guard"
            )

    dirt_detect = shader_function_body(clean, "EFX_AL_AlDetectHigh")
    if "EFX_AL_AmbientDirtLightInt <= 0.0 && debugMode != 7" not in dirt_detect:
        errors.append(f"{rel}: ambient-dirt bright pass must bypass inactive output except its diagnostic view")

    gaussian = shader_function_body(clean, "EFX_AL_GaussBlur22")
    if (
        "blurOffsets[6]" not in gaussian
        or "blurWeights[6]" not in gaussian
        or not re.search(r"for\s*\(\s*int\s+i\s*=\s*1\s*;\s*i\s*<\s*6\s*;\s*\+\+\s*i\s*\)", gaussian)
        or len(re.findall(r"\btex2Dlod\s*\(", gaussian)) != 3
        or "coord + offset" not in gaussian
        or "coord - offset" not in gaussian
    ):
        errors.append(f"{rel}: flare Gaussian must keep the center plus five paired bilinear offsets (11 effective samples)")

    for sampler_name in ("EFX_AL_Flare1Sampler", "EFX_AL_Flare2Sampler"):
        sampler = re.search(
            r"\bsampler\s+" + re.escape(sampler_name) + r"\s*\{([^}]*)\}",
            clean,
        )
        if not sampler or not all(
            re.search(r"\b" + key + r"\s*=\s*LINEAR\b", sampler.group(1))
            for key in ("MinFilter", "MagFilter")
        ):
            errors.append(f"{rel}: {sampler_name} must use linear filtering for exact Gaussian tap pairing")

    flare_start = next(
        (index for index in range(len(pass_names) - 2)
         if pass_names[index:index + 3] == ["FlarePass0", "FlareBlurV", "FlareBlurH"]),
        None,
    )
    if flare_start is None:
        errors.append(f"{rel}: flare extraction and vertical/horizontal blur passes must remain ordered")
    if (
        "EFX_AL_GaussBlur22(texcoord, EFX_AL_Flare1Sampler, blurMult, true)" not in shader_function_body(clean, "EFX_AL_FlareBlurV")
        or "EFX_AL_GaussBlur22(texcoord, EFX_AL_Flare2Sampler, blurMult, false)" not in shader_function_body(clean, "EFX_AL_FlareBlurH")
    ):
        errors.append(f"{rel}: flare blur stages must preserve their source textures and vertical-then-horizontal directions")

    composite = shader_function_body(clean, "EFX_AL_Pixel")
    vignette = shader_function_body(clean, "EFX_AL_VignetteFactor")
    if (
        "EFX_AL_VignetteFactor(" not in composite
        or "rawRGB *= vignetteTransmission;" not in composite
        or not vignette
        or re.search(r"\btex2D(?:lod)?\s*\(", vignette)
        or not re.search(r"\bpass\s+AdaptiveLens\s*\{", clean)
        or re.search(r"\bpass\s+(?:Lens)?Vignette(?:Apply|Composite|Pass)\w*\s*\{", clean)
    ):
        errors.append(f"{rel}: vignette must remain a math-only transmission factor fused into the final composite")


def shader_block_after(source: str, anchor: str) -> str:
    """Extract the balanced brace block following an exact source anchor."""
    start = source.find(anchor)
    if start < 0:
        return ""
    open_brace = source.find("{", start + len(anchor))
    if open_brace < 0:
        return ""
    depth = 0
    for index in range(open_brace, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[open_brace + 1:index]
    return ""


def audit_hot_loop_reuse(root: Path, errors: list[str]) -> None:
    """Protect exact invariant reuse in the AO and Dust per-pixel hot loops."""
    ao_rel = EFFECTS["AO"]["path"]
    ao_path = root / ao_rel
    if not ao_path.is_file():
        errors.append(f"{ao_rel}: missing AO source for hot-loop reuse audit")
    else:
        ao = strip_comments(ao_path.read_text(encoding="utf-8", errors="replace"))
        gtao = shader_function_body(ao, "EFX_AO_GTAOVisibility")
        required_ao = (
            "float sampleDist0 = length(sampleDelta0);",
            "float sampleDist1 = length(sampleDelta1);",
            "sampleDelta0 / max(sampleDist0, 1.0e-5)",
            "sampleDelta1 / max(sampleDist1, 1.0e-5)",
            "saturate(sampleDist0 * falloffMul + falloffAdd)",
            "saturate(sampleDist1 * falloffMul + falloffAdd)",
        )
        if not gtao or any(fragment not in gtao for fragment in required_ao):
            errors.append(
                f"{ao_rel}: GTAO arc taps must reuse raw sample distances for falloff "
                "while retaining the epsilon-floored horizon denominators"
            )
        if "falloffBase0" in gtao or "falloffBase1" in gtao:
            errors.append(f"{ao_rel}: GTAO arc taps still compute redundant falloff lengths")

    gi_rel = EFFECTS["SSGI"]["path"]
    gi_path = root / gi_rel
    if not gi_path.is_file():
        errors.append(f"{gi_rel}: missing GI source for hot-loop reuse audit")
    else:
        gi = strip_comments(gi_path.read_text(encoding="utf-8", errors="replace"))
        gi_core = shader_function_body(gi, "EFX_SSGI_EstimateCore")
        if (
            "const float rtRayDenominator = max((float)rtRays, 1.0);" not in gi_core
            or "indirect = accum / rtRayDenominator;" not in gi_core
            or "rtHitFraction = hitCount / rtRayDenominator;" not in gi_core
            or len(re.findall(r"rtRayDenominator", gi_core)) != 3
            or re.search(r"(?:indirect|rtHitFraction)\s*=\s*\w+\s*/\s*max\s*\(\s*\(float\)\s*rtRays", gi_core)
        ):
            errors.append(
                f"{gi_rel}: GI ray-normalized outputs must reuse the positive, receiver-invariant ray-count reciprocal"
            )

    dust_rel = EFFECTS["Dust"]["path"]
    dust_path = root / dust_rel
    if not dust_path.is_file():
        errors.append(f"{dust_rel}: missing Dust source for hot-loop reuse audit")
        return
    dust = strip_comments(dust_path.read_text(encoding="utf-8", errors="replace"))
    composite = shader_function_body(dust, "EFX_Dust_CompositeCore")
    required_predicates = (
        "const bool hazeConfiguredEnabled = hazeStrength > 0.0 && hazeDensity > 0.0;",
        "const bool hazeEvalEnabled = hazeConfiguredEnabled && !useReducedHaze;",
        "const bool moteEvalEnabled = moteStrength > 0.0 && moteDensity > 0.0;",
    )
    if any(predicate not in composite for predicate in required_predicates):
        errors.append(f"{dust_rel}: per-receiver haze/mote activity predicates must be resolved before marching")

    loop = shader_block_after(composite, "for (int i = 0; i < stepCount")
    required_loop = (
        "if (hazeEvalEnabled)",
        "if (hazeConfiguredEnabled)",
        "if (!useReducedHaze)",
        "[branch] if (moteEvalEnabled)",
        "EFX_Dust_HazeDensity(",
        "EFX_Dust_MoteDensity(",
        "EFX_VCore_StepTransmittance(hazeSigma, stepLen)",
        "EFX_VCore_StepTransmittance(moteSigma, stepLen)",
    )
    if not loop or any(fragment not in loop for fragment in required_loop):
        errors.append(f"{dust_rel}: march loop must reuse resolved activity predicates for density and transmittance work")
    forbidden_loop = (
        "hazeStrength > 0.0 && hazeDensity > 0.0",
        "moteStrength > 0.0 && moteDensity > 0.0",
    )
    if any(fragment in loop for fragment in forbidden_loop):
        errors.append(f"{dust_rel}: march loop repeats predicates already resolved before the loop")

    dead_density_outputs = (
        "densityDebug",
        "moteDebug",
        "hazeDensityDebug",
        "moteDensityDebug",
        "stepHazeDebug",
        "stepMoteDebug",
    )
    if any(re.search(r"\b" + re.escape(name) + r"\b", dust) for name in dead_density_outputs):
        errors.append(f"{dust_rel}: unused per-element density debug outputs/accumulators must remain removed")
    if "out float densityDebug" in dust or "out float moteDebug" in dust:
        errors.append(f"{dust_rel}: density helpers must not expose unread debug out parameters")
    if (
        "float densityFieldDebug = 0.0;" not in composite
        or "densityFieldDebug = max(densityFieldDebug, max(hazeD, moteD));" not in composite
        or "else if (debugMode == 8) diagnostic = densityFieldDebug.xxx;" not in composite
    ):
        errors.append(f"{dust_rel}: combined Density Field diagnostic must continue to use live haze/mote density values")

def shader_function_body(source: str, function_name: str) -> str:
    """Return one balanced shader function body, excluding comments."""
    clean = strip_comments(source)
    match = re.search(r"\b" + re.escape(function_name) + r"\s*\(", clean)
    if match is None:
        return ""
    open_paren = clean.find("(", match.start())
    depth = 0
    close_paren = -1
    for index in range(open_paren, len(clean)):
        if clean[index] == "(":
            depth += 1
        elif clean[index] == ")":
            depth -= 1
            if depth == 0:
                close_paren = index
                break
    if close_paren < 0:
        return ""
    open_brace = clean.find("{", close_paren)
    if open_brace < 0:
        return ""
    depth = 0
    for index in range(open_brace, len(clean)):
        if clean[index] == "{":
            depth += 1
        elif clean[index] == "}":
            depth -= 1
            if depth == 0:
                return clean[open_brace + 1:index]
    return ""


def audit_volumetric_occluded_step_extinction(root: Path, errors: list[str]) -> None:
    """Pin the zero-default setting and its complete path through both volumetric effects."""
    core_path = root / "Shaders/EchelonFX/Core/EchelonFX_RayTracingVolumetric.fxh"
    if not core_path.is_file():
        errors.append("Shaders/EchelonFX/Core/EchelonFX_RayTracingVolumetric.fxh: missing shared volumetric marcher")
        return
    core = core_path.read_text(encoding="utf-8", errors="replace")
    core_clean = strip_comments(core)

    for function_name in (
        "EFX_RT_VolumetricMarchRay",
        "EFX_RT_VolumetricPathTraceRay",
        "EFX_RT_HybridVolumetricRay",
    ):
        signatures = extract_calls(core_clean, function_name)
        if not signatures or "occludedStepExtinction" not in signatures[0][-1]:
            errors.append(f"{function_name}: missing occludedStepExtinction parameter")

    for function_name in ("EFX_RT_VolumetricMarchRay", "EFX_RT_VolumetricPathTraceRay"):
        body = shader_function_body(core_clean, function_name)
        blocked_branch = re.search(
            r"else\s+if\s*\(\s*occludedExtinction\s*>\s*0\.0\s*\)\s*\{([^{}]*)\}",
            body,
        )
        if not blocked_branch:
            errors.append(f"{function_name}: fully blocked steps need a zero-cost-off extinction branch")
            continue
        branch = blocked_branch.group(1)
        required = (
            "max(opticalDepth, 0.0)" in branch
            and "fNext - fPrev" in branch
            and "exp2(" in branch
            and "m.transmittance *= blockedStepT;" in branch
        )
        if not required:
            errors.append(f"{function_name}: blocked-step extinction must update Beer-Lambert transmittance only")

    hybrid_body = shader_function_body(core_clean, "EFX_RT_HybridVolumetricRay")
    hybrid_calls = extract_calls(hybrid_body, "EFX_RT_VolumetricMarchRay")
    if not hybrid_calls or hybrid_calls[0][-1] != "occludedStepExtinction":
        errors.append("EFX_RT_HybridVolumetricRay: must forward occludedStepExtinction to the shared marcher")

    for code in ("Fog", "Dust"):
        rel = EFFECTS[code]["path"]
        path = root / rel
        if not path.is_file():
            continue
        source = path.read_text(encoding="utf-8", errors="replace")
        clean = strip_comments(source)
        uniforms = parse_uniforms(clean)
        name = f"EFX_{code}_RTOccludedStepExtinction"
        info = uniforms.get(name)
        if info is None:
            errors.append(f"{rel}: missing {name}")
            continue
        annotation = info["annotation"]
        minimum = re.search(r"\bui_min\s*=\s*([-+0-9.eE]+)", annotation)
        maximum = re.search(r"\bui_max\s*=\s*([-+0-9.eE]+)", annotation)
        if (
            info["type"] != "float"
            or info["category"] != "Ray Tracing"
            or info["label"] != "Occluded-Step Extinction"
            or parse_default_number(info["default"]) != 0.0
            or minimum is None or float(minimum.group(1)) != 0.0
            or maximum is None or float(maximum.group(1)) != 1.0
        ):
            errors.append(f"{rel}: {name} must be a 0-1 Ray Tracing control defaulting to 0")
        tooltip = info["tooltip"].lower()
        if not all(term in tooltip for term in ("0 preserves", "legacy", "fully blocked", "hybrid", "volumetric path")):
            errors.append(f"{rel}: {name} tooltip must explain the zero-default behavior and affected implementations")

        for function_name in (
            "EFX_RT_VolumetricMarchRay",
            "EFX_RT_VolumetricPathTraceRay",
            "EFX_RT_HybridVolumetricRay",
        ):
            calls = extract_calls(clean, function_name)
            if not calls or any(not args or args[-1] != name for args in calls):
                errors.append(f"{rel}: {function_name} must receive {name} at every call site")


def self_test() -> int:
    fixture = r'''
uniform bool FX_DepthAvailable < source = "bufready_depth"; hidden = true; >;
uniform int FX_Implementation <
    ui_label = "Implementation";
    ui_items = "Basic\0Advanced\0";
    ui_tooltip = "Basic mode > fallback.\n" "Advanced mode.";
> = 0;
uniform int FX_Quality <
    ui_label = "Quality";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip = "Quality.\n";
> = 1;
// uniform int FX_Fake < ui_label = "Fake"; > = 0;
'''
    parsed = parse_uniforms(fixture)
    assert parse_items(parsed["FX_Implementation"]["items"]) == ["Basic", "Advanced"]
    assert parsed["FX_Quality"]["default"] == "1"
    assert parsed["FX_Implementation"]["tooltip"] == "Basic mode > fallback.\nAdvanced mode."
    assert "FX_Fake" not in parsed
    assert "FX_DepthAvailable" not in parsed
    assert extract_calls("f(a, g(b, c), d);", "f") == [["a", "g(b, c)", "d"]]
    assert parse_default_number("0.0") == 0.0
    assert decode_fx_string(r"Film\nGrain\0") == "Film\nGrain\0"

    stable_fixture = """
int FX_Implementation_Stable()
{
    const int selected = FX_Implementation;
    switch (selected)
    {
        case 0: return 1;
        case 1: return 0;
        default: return selected;
    }
}
#define FX_Implementation FX_Implementation_Stable()
"""
    mapping = parse_stable_mapping(stable_fixture, "FX_Implementation")
    assert mapping is not None
    assert mapping["pairs"] == [(0, 1), (1, 0)]
    assert mapping["selects_ui_value"]
    assert mapping["has_safe_fallback"]
    assert mapping["macro_routes_selector"]
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, help="repository root (directory containing Shaders/ and qa/plugins/tools/reshade-shader-harness/)")
    parser.add_argument("--self-test", action="store_true", help="run parser/helper self-tests")
    args = parser.parse_args()
    if args.self_test:
        try:
            self_test()
        except Exception as exc:
            print(f"SELF-TEST FAIL: {exc}", file=sys.stderr)
            return 1
        print("Self-test passed (13 assertions).")
        return 0

    root = (args.root or Path(__file__).resolve().parents[5]).resolve()
    errors: list[str] = []
    tooltip_count = 0
    closure_paths: set[Path] = set()
    for code, spec in EFFECTS.items():
        count, closure = audit_effect(root, code, spec, errors)
        tooltip_count += count
        path = root / spec["path"]
        if path.is_file():
            closure_paths |= audit_include_closure(root, path, [])  # aggregate only; errors collected above
        print(f"[{code}] {spec['path']}: {count} tooltips, {closure} reachable source files")
    audit_kernel_contract(root, errors)
    framework_path = root / FRAMEWORK
    if framework_path.is_file():
        closure_paths |= audit_include_closure(root, framework_path, errors)
    audit_virtual_light_shafts(root, errors)
    audit_adaptive_lens_pass_architecture(root, errors)
    audit_hot_loop_reuse(root, errors)
    audit_volumetric_occluded_step_extinction(root, errors)

    if errors:
        for issue in errors:
            print(f"FAIL: {issue}", file=sys.stderr)
        print(f"FAILED: {len(errors)} contract violation(s), {tooltip_count} tooltips checked.")
        return 1
    print(
        f"PASS: {len(EFFECTS)} effects, {tooltip_count} tooltips, "
        f"{len(closure_paths)} unique include/dependency files; "
        "Implementation/Quality order and legacy-ID maps, local overrides, regional scoping, Virtual Lights shafts, Adaptive Lens filter topology, AO/GI/Dust hot-loop reuse, Dust debug-output cleanup and volumetric occluded-step extinction verified."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
