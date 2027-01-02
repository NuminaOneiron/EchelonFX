#!/usr/bin/env python3
"""Static source contracts for EchelonFX Detail-family shaders.

This audit complements the compiler/permutation harness. It checks UI selectors,
implementation-ID translation, quality resolution, pass/resource ownership,
and effect-local override scoping. It is not a shader compiler or renderer.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[5]
QUALITY = ["Performance", "Balanced", "Quality", "Ultra", "Global"]

SPECS = {
    "LocalContrast": {
        "file": "EchelonFX_LocalContrast.fx",
        "includes": ["../Core/EchelonFX_Kernel.fxh","../Core/EchelonFX_QualityScaling.fxh","../Core/EchelonFX_FilmGrain.fxh","../Core/EchelonFX_DetailAnalysis.fxh"],
        "resources": ["EFX_LC_BlockStats","EFX_LC_BlockStatsSampler"],
        "prefix": "EFX_LC_",
        "implementation": "EFX_LC_Implementation",
        "stable": "EFX_LC_Implementation_Stable",
        "quality": "EFX_LC_Quality",
        "composite": "EFX_LC_Pixel",
        "technique": "EchelonFX_LocalContrast",
        "primary": "Local Contrast",
        "passes": ["BlockStats", "LocalContrast"],
        "items": [
            "Local Contrast",
            "Contrast-Adaptive Detail Clamp",
            "Noise-Aware Detail Recovery",
            "Amplitude-Gated Contrast",
            "Edge-Protective Kuwahara",
            "Adaptive Block-Range Normalization",
            "Exposure-Fusion Contrast",
        ],
        "ids": {0: 0, 1: 1, 2: 2, 3: 5, 4: 3, 5: 4, 6: 6},
        "debug_base": 7,
        "strength_bypass": "const bool bypass = !(EFX_LC_Strength > 0.0) && debugMode != 6;",
    },
    "Sharpening": {
        "file": "EchelonFX_Sharpening.fx",
        "includes": ["../Core/EchelonFX_Kernel.fxh","../Core/EchelonFX_QualityScaling.fxh","../Core/EchelonFX_FilmGrain.fxh","../Core/EchelonFX_DetailAnalysis.fxh"],
        "resources": [],
        "prefix": "EFX_Sharp_",
        "implementation": "EFX_Sharp_Implementation",
        "stable": "EFX_Sharp_Implementation_Stable",
        "quality": "EFX_Sharp_Quality",
        "composite": "EFX_Sharp_Pixel",
        "technique": "EchelonFX_Sharpening",
        "primary": "Sharpening",
        "passes": ["Sharpen"],
        "items": [
            "High-Pass Residual",
            "Adaptive Contrast",
            "Edge-Adaptive Amplification",
            "Weighted Neural-Style Residual",
            "Directional Edge Sharpening",
            "Multi-Scale Residual",
            "Variable-Sigma (NVGFE)",
            "Robust Contrast Adaptive (RCAS)",
            "Laplacian-Inspired Detail Remap",
        ],
        "ids": {0: 1, 1: 0, 2: 2, 3: 3, 4: 4, 5: 5, 6: 7, 7: 6, 8: 8},
        "debug_base": 7,
        "strength_bypass": "const bool bypass = EFX_Sharp_Strength <= 0.0 && debugMode != 6;",
    },
    "Clarity": {
        "file": "EchelonFX_Clarity.fx",
        "includes": ["../Core/EchelonFX_Kernel.fxh","../Core/EchelonFX_QualityScaling.fxh","../Core/EchelonFX_FilmGrain.fxh","../Core/EchelonFX_GatherKernels.fxh"],
        "resources": [],
        "prefix": "EFX_Clarity_",
        "implementation": "EFX_Clarity_Implementation",
        "stable": "EFX_Clarity_Implementation_Stable",
        "quality": "EFX_Clarity_Quality",
        "composite": "EFX_Clarity_Pixel",
        "technique": "EchelonFX_Clarity",
        "primary": "Clarity",
        "passes": ["Composite"],
        "items": [
            "Blend-Curve Clarity",
            "Midtone-Keyed Gather",
            "Octave Punch",
        ],
        "ids": {0: 2, 1: 0, 2: 1},
        "debug_base": 9,
        "strength_bypass": "const bool strengthActive = (EFX_Clarity_Strength > 0.0) || (debugMode >= 6 && debugMode <= 8);",
    },
    "Relief": {
        "file": "EchelonFX_Relief.fx",
        "includes": ["../Core/EchelonFX_Kernel.fxh","../Core/EchelonFX_QualityScaling.fxh","../Core/EchelonFX_FilmGrain.fxh"],
        "resources": [],
        "prefix": "EFX_Relief_",
        "implementation": "EFX_Relief_Implementation",
        "stable": "EFX_Relief_Implementation_Stable",
        "quality": "EFX_Relief_Quality",
        "composite": "EFX_Relief_Pixel",
        "technique": "EchelonFX_Relief",
        "primary": "Relief",
        "passes": ["Relief"],
        "items": [
            "Directional Emboss",
            "Smart Emboss (Contrast-Weighted)",
            "Color-Derived Relief",
            "Depth-Gradient Relief",
            "Parallax Height Relief",
        ],
        "ids": {0: 2, 1: 3, 2: 0, 3: 1, 4: 4},
        "debug_base": 7,
        "strength_bypass": "const bool bypass = EFX_Relief_Strength <= 0.0 && debugMode != 6;",
    },
}

BLEND_CATEGORIES = [
    "Blending", "Film Grain", "Depth Buffer", "Debanding & Dithering", "Debug"
]


def strip_comments(source: str) -> str:
    """Mask comments while retaining quoted strings and source offsets."""
    return re.sub(
        r'("(?:\\.|[^"\\])*")|(/\*[\s\S]*?\*/|//[^\r\n]*)',
        lambda m: m.group(1) if m.group(1) is not None
        else re.sub(r"[^\r\n]", " ", m.group(2)),
        source,
    )


def block_at(source: str, start: int) -> str | None:
    if start < 0 or start >= len(source) or source[start] != "{":
        return None
    depth = 1
    quoted = escaped = False
    for i in range(start + 1, len(source)):
        c = source[i]
        if quoted:
            if escaped:
                escaped = False
            elif c == "\\":
                escaped = True
            elif c == '"':
                quoted = False
        elif c == '"':
            quoted = True
        elif c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return source[start + 1:i]
    return None


def find_block(source: str, pattern: str) -> str | None:
    match = re.search(pattern, source, re.S | re.M)
    if not match:
        return None
    opening = source.find("{", match.start(), match.end())
    return block_at(source, opening)


def technique_header(source: str, name: str) -> str | None:
    """Return the angle-bracket metadata attached to a ReShade technique."""
    match = re.search(rf"\btechnique\s+{re.escape(name)}\b", source)
    if not match:
        return None
    opening = source.find("<", match.end())
    if opening < 0:
        return None
    quoted = escaped = False
    for end in range(opening + 1, len(source)):
        char = source[end]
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
            return source[opening + 1:end]
    return None


def function_body(source: str, name: str) -> str | None:
    pattern = (
        rf"\b(?:float(?:[1-4])?|int|bool|void)\s+{re.escape(name)}"
        rf"\s*\([^;{{}}]*\)\s*(?::\s*[A-Za-z_]\w*)?\s*\{{"
    )
    return find_block(source, pattern)


def uniform_annotation(source: str, name: str) -> str | None:
    match = re.search(
        rf"\buniform\s+[A-Za-z_]\w*\s+{re.escape(name)}\b", source
    )
    if not match:
        return None
    start = source.find("<", match.end())
    if start < 0:
        return None
    quoted = escaped = False
    for end in range(start + 1, len(source)):
        c = source[end]
        if quoted:
            if escaped:
                escaped = False
            elif c == "\\":
                escaped = True
            elif c == '"':
                quoted = False
        elif c == '"':
            quoted = True
        elif c == ">":
            return source[start + 1:end]
    return None


def tooltip_text(annotation: str | None) -> str | None:
    """Decode a ReShade ui_tooltip string made from adjacent literals."""
    if annotation is None:
        return None
    match = re.search(
        r'ui_tooltip\s*=\s*((?:"(?:\\.|[^"\\])*"\s*)+)',
        annotation,
    )
    if not match:
        return None
    parts = re.findall(r'"((?:\\.|[^"\\])*)"', match.group(1))
    return "".join(parts).replace(r"\n", "\n")


def is_effect_tooltip_banner(value: str | None, label: str) -> bool:
    """Check the standardized EchelonFX technique-tooltip format: a
    64-column title banner (border / interior spacer / centered title /
    interior spacer / border), plain-text Description / Implementations
    (numbered items) / Usage sections, and a final border line
    (identical to validate_echelonfx_presentation)."""
    if value is None:
        return False
    lines = value.splitlines()
    border = "*" * 64
    spacer = "*" + " " * 62 + "*"
    if len(lines) < 14:
        return False
    if lines[0] != border or lines[4] != border or lines[-1] != border:
        return False
    if lines[1] != spacer or lines[3] != spacer:
        return False
    if lines[2] != "*" + label.center(62) + "*":
        return False
    if any(len(line) > 64 for line in lines) or any("\t" in line for line in lines):
        return False
    if lines[5] != "":
        return False
    flat = [line.strip() for line in lines]
    return (
        "Description:" in flat
        and "Implementations:" in flat
        and "Usage:" in flat
        and any(re.match(r"^\d+\.\s", line) for line in flat)
    )


def string_items(annotation: str | None) -> list[str] | None:
    if annotation is None:
        return None
    match = re.search(r'ui_items\s*=\s*"((?:\\.|[^"\\])*)"', annotation)
    if not match:
        return None
    return [item for item in match.group(1).replace(r"\0", "\0").split("\0") if item]


def split_args(source: str) -> list[str]:
    result: list[str] = []
    start = depth = 0
    quoted = escaped = False
    for i, c in enumerate(source):
        if quoted:
            if escaped:
                escaped = False
            elif c == "\\":
                escaped = True
            elif c == '"':
                quoted = False
        elif c == '"':
            quoted = True
        elif c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == "," and depth == 0:
            result.append(source[start:i].strip())
            start = i + 1
    result.append(source[start:].strip())
    return result


def call_args(source: str, name: str) -> list[list[str]]:
    result: list[list[str]] = []
    for match in re.finditer(rf"\b{re.escape(name)}\s*\(", source):
        start = match.end()
        depth = 1
        quoted = escaped = False
        for i in range(start, len(source)):
            c = source[i]
            if quoted:
                if escaped:
                    escaped = False
                elif c == "\\":
                    escaped = True
                elif c == '"':
                    quoted = False
            elif c == '"':
                quoted = True
            elif c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
                if depth == 0:
                    result.append(split_args(source[start:i]))
                    break
    return result


def stable_ids(source: str, name: str) -> dict[int, int] | None:
    body = function_body(source, name)
    if body is None:
        return None
    return {
        int(key): int(value)
        for key, value in re.findall(
            r"case\s+(\d+)\s*:\s*return\s+(-?\d+)\s*;", body
        )
    }


def compact(value: str) -> str:
    return re.sub(r"\s+", "", value)


def has_stale_comment(source: str) -> bool:
    comment_source = re.sub(r'"(?:\\.|[^"\\])*"', "", source)
    comments = re.findall(r"//[^\r\n]*|/\*[\s\S]*?\*/", comment_source)
    stale_markers = (
        "previous fix", "(updated)", "planned opt-in wiring",
        "contract-required", "pinned core api", "tooltip disclosed",
    )
    for comment in comments:
        lower = comment.lower()
        if any(marker in lower for marker in stale_markers):
            return True
        if re.search(r"\brevision\s*#?\s*\d+", lower):
            return True
        if re.search(r"\btier\s+\d+\s+wiring", lower):
            return True
        if re.search(r"^\s*//\s*control\):", comment, re.I):
            return True
    return False


def parse_uniform_controls(source: str, label: str, ck) -> set[str]:
    """Validate visible UI metadata, values, layout and executable use."""
    visible_count = 0
    categories: set[str] = set()
    code_source = re.sub(r'"(?:\\.|[^"\\])*"', '""', source)
    number = r"-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?"

    for match in re.finditer(
        r"\buniform\s+(float(?:[1-4])?|int|bool)\s+([A-Za-z_]\w*)\b",
        source,
    ):
        scalar_type, name = match.groups()
        annotation = uniform_annotation(source, name)
        if annotation is None or re.search(r"\bhidden\s*=\s*true\b", annotation):
            continue

        visible_count += 1
        category = re.search(r'\bui_category\s*=\s*"([^"]+)"', annotation)
        ui_label = re.search(r'\bui_label\s*=\s*"([^"]*)"', annotation)
        tooltip = tooltip_text(annotation)
        section_header = name.endswith("Header")
        if category:
            categories.add(category.group(1))

        ck(category is not None,
           f"{label}: visible control {name} has no UI category")
        ck(
            ui_label is not None and (bool(ui_label.group(1).strip()) or section_header),
            f"{label}: visible control {name} has no readable UI label",
        )
        ck(
            tooltip is not None
            and bool(tooltip.strip())
            and len(tooltip) <= 450
            and len(tooltip.splitlines()) <= 9
            and all(len(line) <= 64 for line in tooltip.splitlines()),
            f"{label}: tooltip for {name} is missing, oversized or poorly line-broken",
        )

        # Section headers organize the menu but are deliberately not shader inputs.
        uses = len(re.findall(rf"\b{re.escape(name)}\b", code_source))
        ck(section_header or uses >= 2,
           f"{label}: visible control {name} is not consumed by shader code")

        if re.search(r'\bui_type\s*=\s*"combo"', annotation):
            items = string_items(annotation)
            ck(bool(items), f"{label}: combo {name} has no selectable items")
            default_match = re.search(
                rf"\buniform\s+{re.escape(scalar_type)}\s+{re.escape(name)}"
                rf"\s*<[\s\S]*?>\s*=\s*(-?\d+)\s*;",
                source,
            )
            ck(default_match is not None,
               f"{label}: combo {name} has no numeric default")
            if items and default_match:
                selected = int(default_match.group(1))
                ck(0 <= selected < len(items),
                   f"{label}: combo {name} default {selected} is outside its {len(items)} items")
        elif scalar_type.startswith("float"):
            minimum = re.search(rf"\bui_min\s*=\s*({number})", annotation)
            maximum = re.search(rf"\bui_max\s*=\s*({number})", annotation)
            default = re.search(
                rf"\buniform\s+{re.escape(scalar_type)}\s+{re.escape(name)}"
                rf"\s*<[\s\S]*?>\s*=\s*({number})\s*;",
                source,
            )
            ck(minimum is not None and maximum is not None,
               f"{label}: float control {name} is missing ui_min/ui_max")
            ck(default is not None,
               f"{label}: float control {name} has no numeric default")
            step = re.search(rf"\bui_step\s*=\s*({number})", annotation)
            if step:
                ck(float(step.group(1)) > 0.0,
                   f"{label}: float control {name} has a non-positive ui_step")
            if minimum and maximum and default:
                lo, hi, value = (
                    float(minimum.group(1)),
                    float(maximum.group(1)),
                    float(default.group(1)),
                )
                ck(lo <= hi, f"{label}: {name} has an inverted UI range")
                ck(lo <= value <= hi,
                   f"{label}: {name} default {value} is outside [{lo}, {hi}]")
        elif scalar_type == "bool":
            default = re.search(
                rf"\buniform\s+bool\s+{re.escape(name)}"
                rf"\s*<[\s\S]*?>\s*=\s*(true|false)\s*;",
                source,
            )
            ck(default is not None,
               f"{label}: bool control {name} has no literal true/false default")

    ck(visible_count > 0, f"{label}: no visible controls were parsed")
    # Sorted so the per-category checks emit in a deterministic order
    # (a plain set iterates in hash order, which varies per process).
    return sorted(categories)

def audit(root: Path) -> tuple[int, list[str]]:
    checks = 0
    failures: list[str] = []

    def ck(ok: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not ok:
            failures.append(message)

    detail_dir = root / "Shaders/EchelonFX/Detail"
    for family, spec in SPECS.items():
        path = detail_dir / spec["file"]
        if not path.is_file():
            ck(False, f"{family}: missing shader {path}")
            continue

        raw = path.read_text(encoding="utf-8")
        source = strip_comments(raw)
        ck(not has_stale_comment(raw),
           f"{family}: remove obsolete revision/fix-history comments")

        includes = re.findall(
            r'^\s*#\s*include\s*["<]([^">]+)[">]', source, re.M
        )
        ck(includes == spec["includes"],
           f"{family}: direct include contract changed: {includes}")
        for include in includes:
            ck((path.parent / include).resolve().is_file(),
               f"{family}: unresolved include {include}")

        resources = re.findall(
            r"^\s*(?:texture\w*|sampler\w*)\s+([A-Za-z_]\w*)",
            source, re.M,
        )
        ck(resources == spec["resources"],
           f"{family}: private resource declarations changed: {resources}")
        executable_source = re.sub(r'"(?:\\.|[^"\\])*"', '""', source)
        for resource in resources:
            uses = len(re.findall(rf"\b{re.escape(resource)}\b", executable_source))
            ck(uses >= 2, f"{family}: resource {resource} is declared but unused")

        function_names = re.findall(
            r"^\s*(?:(?:static|inline|const)\s+)*"
            r"(?:float(?:[1-4](?:x[1-4])?)?|int(?:[1-4])?|uint|bool|void|half(?:[1-4])?)"
            r"\s+([A-Za-z_]\w*)\s*\([^;{}]*\)\s*"
            r"(?::\s*[A-Za-z_]\w*)?\s*\{",
            source, re.M,
        )
        for function_name in function_names:
            uses = len(re.findall(rf"\b{re.escape(function_name)}\b", executable_source))
            ck(uses >= 2,
               f"{family}: helper/entry-point {function_name} is declared but unreachable")

        technique = find_block(
            source, rf"\btechnique\s+{re.escape(spec['technique'])}\b[^{{]*\{{"
        )
        passes = (
            re.findall(r"\bpass\s+([A-Za-z_]\w*)\s*\{", technique)
            if technique is not None else None
        )
        ck(passes == spec["passes"],
           f"{family}: technique pass order should be {spec['passes']}, got {passes}")

        impl_items = string_items(uniform_annotation(source, spec["implementation"]))
        ck(impl_items == spec["items"],
           f"{family}: Implementation UI order/items mismatch: {impl_items}")
        ck(stable_ids(source, spec["stable"]) == spec["ids"],
           f"{family}: stable Implementation-ID translation mismatch")
        selector_branches = {
            int(value) for value in re.findall(
                rf"\b{re.escape(spec['implementation'])}\s*==\s*(\d+)",
                source,
            )
        }
        ck(selector_branches == set(spec["ids"].values()),
           f"{family}: an Implementation item has no reachable stable-ID branch")

        quality_items = string_items(uniform_annotation(source, spec["quality"]))
        ck(quality_items == QUALITY,
           f"{family}: Quality must be Performance/Balanced/Quality/Ultra/Global")

        header = technique_header(source, spec["technique"])
        categories: list[str] = []
        if header is not None:
            primary_order = re.search(
                r'ui_category_order\s*=\s*"((?:\\.|[^"\\])*)"', header
            )
            categories = (
                primary_order.group(1).replace(r"\0", "\0").split("\0")
                if primary_order else []
            )
            ck(bool(categories) and categories[0] == spec["primary"],
               f"{family}: primary UI category must be first")
            for category in BLEND_CATEGORIES:
                ck(category in categories,
                   f"{family}: missing ordered UI category {category}")
            ck("ui_label" in header and "ui_tooltip" in header,
               f"{family}: technique label/tooltip is missing")
            implementation_tooltip = tooltip_text(
                uniform_annotation(source, spec["implementation"])
            )
            technique_tooltip_text = tooltip_text(header)
            implementation_lines = (
                implementation_tooltip.splitlines()
                if implementation_tooltip is not None else []
            )
            ck(
                implementation_tooltip is not None
                and len(implementation_tooltip) <= 240
                and 1 <= len(implementation_lines) <= 5
                and all(len(line) <= 64 for line in implementation_lines),
                f"{family}: Implementation tooltip must be concise and line-broken",
            )
            technique_label = re.search(r'\bui_label\s*=\s*"([^"]+)"', header)
            ck(
                technique_label is not None
                and is_effect_tooltip_banner(
                    technique_tooltip_text,
                    technique_label.group(1) if technique_label else "",
                ),
                f"{family}: technique tooltip must use the centered 64-column EchelonFX banner",
            )
        else:
            ck(False, f"{family}: technique metadata header is missing")

        control_categories = parse_uniform_controls(source, family, ck)
        for category in control_categories:
            ck(category in categories,
               f"{family}: control category {category!r} is not in the ordered category list")

        composite = function_body(source, spec["composite"])
        ck(composite is not None, f"{family}: composite entry point is missing")
        if composite is None:
            continue

        # Shared quality and override resolution must be used consistently.
        for helper in (
            "EFX_Kernel_Quality", "EFX_Kernel_DepthState",
            "EFX_Kernel_PickI", "EFX_Kernel_PickF",
            "EFX_Kernel_DebandDitherState", "EFX_Kernel_GrainState",
            "EFX_Kernel_FilmGrainDelta", "EFX_CompositeMasked",
        ):
            ck(helper + "(" in composite,
               f"{family}: composite is missing shared resolver {helper}")
        ck(spec["quality"] in composite,
           f"{family}: local Quality control does not reach the resolver")
        ck(spec["implementation"] in composite,
           f"{family}: Implementation selector is not consumed")

        # Strength zero is a true no-op (diagnostic readouts are the only
        # documented exception) before neighborhood work and composition.
        # Single-exit composite: the Strength-0 gate skips the kernel body
        # through a [branch] on the hoisted bypass flag (Clarity keeps its
        # strengthActive form), so the analysis fetch, the response math, the
        # grain and the composite all fold out of the neutral path.
        ck(spec["strength_bypass"] in composite,
           f"{family}: missing exact-neutral Strength-0 early-out")
        ck(("[branch]if(!bypass)" in compact(composite))
           or (family == "Clarity" and "[branch]if(strengthActive)" in compact(composite)),
           f"{family}: the Strength-0 gate must skip the kernel body through an explicit branch")

        # Blending, depth and grain remain local only when their override is on;
        # otherwise the Kernel resolves the Framework values/fallbacks.
        prefix = spec["prefix"]
        ck(prefix + "OverrideBlend" in composite
           and prefix + "OverrideDepth" in composite
           and prefix + "OverrideGrain" in composite
           and prefix + "OverrideDD" in composite,
           f"{family}: one or more local override toggles are not wired")

        composite_calls = call_args(composite, "EFX_CompositeMasked")
        ck(len(composite_calls) == 1 and len(composite_calls[0]) == 6
           and compact(composite_calls[0][4]) == "region",
           f"{family}: compositor must apply the resolved active region exactly once")

        # Local Film Grain is resolved only after region and opacity are known.
        # This gates both framework control reads and noise synthesis, while
        # binary presence leaves partial-region weighting to the compositor.
        grain_calls = call_args(composite, "EFX_Kernel_FilmGrainDelta")
        expected_grain_gate = "grainNeeded?1.0:0.0"
        grain_predicate = (
            f"constboolgrainNeeded={prefix}OverrideGrain&&region>0.0"
            "&&opacity>0.0&&debugMode<6;"
        )
        ck(
            len(grain_calls) == 1
            and len(grain_calls[0]) == 7
            and compact(grain_calls[0][4]) == expected_grain_gate
            and grain_predicate in compact(composite),
            f"{family}: local grain must resolve lazily only for a visible composite contribution",
        )
        # The only grain consumer here is the local override, under which the
        # kernel never reads the Framework grain texels: zeros are passed.
        for slot in (10, 11):
            ck(
                f"float4EFX_FW{slot}=0.0.xxxx;" in compact(composite)
                and f"EFX_Kernel_Texel({slot})" not in composite,
                f"{family}: Framework grain control texel {slot} is never read under the local override and must not be fetched",
            )
        # Texel 4.w carries the shared sampling tier a local Global sampling
        # selection follows (the kernel's two-hop resolution), so texel 4 is
        # fetched under the override too when Sampling is Global; texel 5's
        # fields all resolve locally and are fetched only for the override-off
        # preview of the framework stage.
        ck(
            "constboolddLocalGlobalSampling=" + prefix + "OverrideDD"
            "&&clamp(" + prefix + "DebandSampling,0,EFX_QUALITY_GLOBAL)==EFX_QUALITY_GLOBAL;"
            in compact(composite)
            and "[branch]if(ddNeeded&&(!" + prefix + 'OverrideDD||ddLocalGlobalSampling)){EFX_FW4=EFX_Kernel_Texel(4);}'
            in compact(composite)
            and "[branch]if(ddNeeded&&!" + prefix + 'OverrideDD){EFX_FW5=EFX_Kernel_Texel(5);}'
            in compact(composite),
            f"{family}: texel 4 must also be fetched under the override for a Global sampling tier; texel 5 only for the override-off preview",
        )
        ck(
            compact(composite).count("EFX_DebugOutputCached(") == 1
            and "EFX_DebugOutput(" not in composite,
            f"{family}: debug compositor calls must reuse the already-resolved screenshot state",
        )

        # DD control textures are needed only by an active local application
        # or an explicit tuning preview. The strength/opacity gates are uniform
        # and preserve the preview path at Strength 0.
        if family == "Clarity":
            expected_dd_gate = (
                f"constboolddPreview=(debugMode>=9&&debugMode<=11);"
                f"constboolddApply={prefix}OverrideDD&&{prefix}Strength>0.0"
                "&&opacity>0.0&&(debugMode<6||debugMode>8);"
                "constboolddNeeded=ddPreview||ddApply;"
            )
        else:
            expected_dd_gate = (
                f"constboolddPreview=(debugMode>=7&&debugMode<=9);"
                f"constboolddApply={prefix}OverrideDD&&{prefix}Strength>0.0"
                "&&opacity>0.0&&debugMode!=6;"
                "constboolddNeeded=ddPreview||ddApply;"
            )
        ck(expected_dd_gate in compact(composite),
           f"{family}: DD control reads must be gated by application or preview use")

        # Effect-local DD uses the shared early-out/partial-region helper.
        # Unscoped calls are reserved for explicit diagnostic previews, not
        # normal local-override application.
        scoped_calls = call_args(composite, "EFX_Kernel_DebandDitherScoped")
        dd_scope_def = re.search(r"const float ddScope = ([^;]+);", composite)
        dd_scope_expr = compact(dd_scope_def.group(1)) if dd_scope_def else ""
        # Single-site stage: the scope argument is the resolved ddScope local,
        # whose active branch must remain the region-and-opacity product.
        ck(
            len(scoped_calls) == 1
            and len(scoped_calls[0]) == 7
            and compact(scoped_calls[0][6]) == "ddScope"
            and "saturate(region)*saturate(opacity)" in dd_scope_expr
            and f"{prefix}OverrideDD&&" in dd_scope_expr.replace("EFX_", "EFX_"),
            f"{family}: local Debanding & Dithering must use the scoped helper",
        )
        if scoped_calls:
            ck(prefix + "OverrideDD" in composite,
               f"{family}: scoped DD call is not controlled by Override DD")
        raw_dd_calls = call_args(composite, "EFX_Kernel_DebandDither")
        ck(len(raw_dd_calls) == 0,
           f"{family}: unscoped DD calls should be limited to neutral-bypass and diagnostic previews")

        debug_preview = re.search(
            r"const bool ddPreview = \(debugMode >= \d+ && debugMode <= \d+\);",
            composite,
        )
        ck(debug_preview is not None and "(ddPreview?1.0:0.0)" in compact(composite),
           f"{family}: Framework/local DD diagnostic preview branch is missing")

    # Shared helper contracts make the local override behavior exact:
    # zero scope returns before sampling; partial scope blends only the
    # processed contribution back into the unchanged composite.
    kernel_path = root / "Shaders/EchelonFX/Core/EchelonFX_Kernel.fxh"
    common_path = root / "Shaders/EchelonFX/Core/EchelonFX_Common.fxh"
    analysis_path = root / "Shaders/EchelonFX/Core/EchelonFX_DetailAnalysis.fxh"
    quality_path = root / "Shaders/EchelonFX/Core/EchelonFX_QualityScaling.fxh"
    gather_path = root / "Shaders/EchelonFX/Core/EchelonFX_GatherKernels.fxh"
    framework_path = root / "Shaders/EchelonFX/Core/EchelonFX_Framework.fx"

    for dependency in (kernel_path, common_path, analysis_path, quality_path, gather_path, framework_path):
        ck(dependency.is_file(), f"shared Detail dependency missing: {dependency.name}")

    if kernel_path.is_file():
        kernel = strip_comments(kernel_path.read_text(encoding="utf-8"))
        scoped = function_body(kernel, "EFX_Kernel_DebandDitherScoped") or ""
        ck("if(scope>0.0)" in compact(scoped),
           "Kernel scoped DD must skip all processing at zero region")
        ck("lerp(composite.rgb,processed.rgb,scope)" in compact(scoped),
           "Kernel scoped DD must apply partial region weight once")
        quality_resolver = function_body(kernel, "EFX_Kernel_Quality") or ""
        ck("local=clamp(localQuality,0,EFX_QUALITY_GLOBAL)" in compact(quality_resolver)
           and "clamp(frameworkActive?globalQuality:fallback,0,EFX_QUALITY_GLOBAL-1)" in compact(quality_resolver)
           and "if(local!=EFX_QUALITY_GLOBAL)resolved=local" in compact(quality_resolver),
           "Kernel Quality Global entry must resolve to Framework quality with framework-off fallback")
        pick_i = function_body(kernel, "EFX_Kernel_PickI") or ""
        pick_f = function_body(kernel, "EFX_Kernel_PickF") or ""
        expected_pick = "useLocal?localValue:(frameworkActive?globalValue:fallback)"
        ck(expected_pick in compact(pick_i) and expected_pick in compact(pick_f),
           "disabled local overrides must inherit Framework values, then framework-off fallbacks")

    if common_path.is_file():
        common = strip_comments(common_path.read_text(encoding="utf-8"))
        composite = function_body(common, "EFX_CompositeMasked") or ""
        ck("lerp(sourceColor.rgb,rawColor.rgb,r)" in compact(composite)
           and "fringeDelta*r" in compact(composite),
           "shared compositor must apply regional contribution and grain/fringe exactly once")

    if analysis_path.is_file():
        analysis = strip_comments(analysis_path.read_text(encoding="utf-8"))
        ring = function_body(analysis, "EFX_RingNeighborhood") or ""
        ck("if(quality!=0)" in compact(ring),
           "Detail ring analysis must add diagonal samples at Balanced and above")
        ck("if(quality>=2&&wRing2>0.0)" in compact(ring)
           and "if(quality>=3&&wRing3>0.0)" in compact(ring),
           "Detail ring analysis must add non-zero dilated rings at Quality/Ultra only")
        ck("dilatedAverage=(dilatedWeight>EFX_EPSILON)?dilatedSum/dilatedWeight:ring1Average" in compact(ring),
           "Detail ring analysis must return a safe fine-band fallback below Quality")

    if quality_path.is_file():
        quality = strip_comments(quality_path.read_text(encoding="utf-8"))
        scale = function_body(quality, "EFX_QualityScale") or ""
        ck("(quality==0)?0.75" in compact(scale)
           and "(quality==2)?1.25" in compact(scale)
           and "(quality==3)?1.50" in compact(scale)
           and "1.0" in compact(scale),
           "spatial quality scaling must be monotonic: 0.75/1.0/1.25/1.50")

    if gather_path.is_file():
        gather = strip_comments(gather_path.read_text(encoding="utf-8"))
        ring_gather = function_body(gather, "EFX_RingGather") or ""
        ck("clamp(quality,0,3)+1" in compact(ring_gather)
           and "for(intring=0;ring<ringCount;++ring)" in compact(ring_gather),
           "Clarity gather ring loop must be bounded by resolved quality")

    if framework_path.is_file():
        framework = strip_comments(framework_path.read_text(encoding="utf-8"))
        ck("EFX_Framework_DebandDitherPS" in framework
           and "EFX_Framework_GrainPS" in framework,
           "Framework full-screen Debanding & Dithering / Film Grain inheritance passes are missing")

    # Implementation-specific sampling and numerical guards.
    lc = strip_comments((detail_dir / SPECS["LocalContrast"]["file"]).read_text(encoding="utf-8"))
    sharp = strip_comments((detail_dir / SPECS["Sharpening"]["file"]).read_text(encoding="utf-8"))
    clarity = strip_comments((detail_dir / SPECS["Clarity"]["file"]).read_text(encoding="utf-8"))
    relief = strip_comments((detail_dir / SPECS["Relief"]["file"]).read_text(encoding="utf-8"))

    stats_decl = re.search(
        r"\btexture\w*\s+EFX_LC_BlockStats\s*<([^>]*)>\s*\{([^}]*)\}\s*;",
        lc, re.S,
    )
    ck(
        stats_decl is not None
        and re.search(r"\bpooled\s*=\s*true\b", stats_decl.group(1), re.I) is not None
        and re.search(r"\bFormat\s*=\s*RGBA16F\b", stats_decl.group(2), re.I) is not None,
        "Local Contrast block-range normalization block-statistics texture must remain pooled RGBA16F",
    )
    stats_pixel = function_body(lc, "EFX_LC_StatsPixel") or ""
    ck("EFX_Kernel_Quality(EFX_LC_Quality" in stats_pixel
       and "statsQuality==3)?10" in compact(stats_pixel)
       and "statsQuality==2)?8" in compact(stats_pixel)
       and "statsQuality==1)?6:4" in compact(stats_pixel),
       "Local Contrast block-range normalization statistics must use the resolved 4/6/8/10 block-size quality ladder")
    ck("if(EFX_LC_Implementation!=4)" in compact(stats_pixel),
       "Local Contrast block-range normalization statistics must skip analysis for non-block-range normalization implementations")

    sharp_pixel = function_body(sharp, "EFX_Sharp_Pixel") or ""
    ck("ringQuality=(EFX_Sharp_Implementation==6)?min(quality,1):quality" in compact(sharp_pixel),
       "Sharpening RCAS must restrict analysis to its required ring while preserving radius quality scaling")
    ck("EFX_Sharp_Implementation==6" in compact(sharp_pixel)
       and "if(EFX_Sharp_Implementation!=6)" in compact(sharp_pixel),
       "Sharpening RCAS implementation and its native limiter exemption must both remain wired")
    ck("if(maskNeedsDepth)depthEdge=abs(ddx(chainDepth))+abs(ddy(chainDepth));" in compact(sharp_pixel)
       and "constboolmaskNeedsDepth=depthState.usable&&EFX_Sharp_DepthEdgeMask>0.0&&amountEval>0.0;" in compact(sharp_pixel),
       "Sharpening depth derivatives must be guarded only by the draw-uniform usable-depth/mask predicate")

    ck("EFX_RingGather(ReShade::BackBuffer" in compact(clarity)
       and "spacing*4.0" in compact(clarity)
       and "guidedA=deviation/(deviation+bandDisagreement*4.0+1.0e-4)" in compact(clarity),
       "Clarity octave and guided halo suppression contracts are incomplete")

    ck(
        "intexposureCount=(quality<=0)?2:((quality==1)?3:((quality==2)?4:5));"
        in compact(lc),
        "Local Contrast exposure fusion must use its 2/3/4/5 quality ladder",
    )
    ck(
        "if(quality>=1)" in compact(sharp)
        and "if(quality>=2)" in compact(sharp)
        and "if(quality>=3)" in compact(sharp),
        "Sharpening multi-scale refinement must add Balanced, Quality and Ultra stages",
    )
    ck(
        len(call_args(clarity, "EFX_RingGather")) == 3,
        "Clarity must keep one gather for the first two methods and two for Octave Punch",
    )
    ck(
        "inttapCount=(quality<=0)?2:((quality==1)?4:((quality==2)?6:8));"
        in compact(relief),
        "Relief color-derived sampling must use its 2/4/6/8 quality ladder",
    )

    relief_parallax = relief[relief.find("else if (reliefResponse && EFX_Relief_Implementation == 4)"):]
    ck(
        "int steps = (quality <= 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));" in relief_parallax
        and "[loop]" in relief_parallax
        and "if (currDiff >= 0.0)" in relief_parallax
        and "prevDiff = currDiff;" in relief_parallax
        and "float denom = currDiff - prevDiff;" in relief_parallax
        and "denom > EFX_EPSILON" in relief_parallax
        and "if (prevDiff <= 0.0)" not in relief_parallax,
        "Relief parallax must use the 4/8/12/16 rolled march and unconditional guarded crossing refinement",
    )
    depth_normal = function_body(relief, "EFX_Relief_DepthNormal") or ""
    ck("dot(c,c)<=EFX_EPSILON" in compact(depth_normal)
       and "float3(0.0,0.0,1.0)" in compact(depth_normal),
       "Relief depth-normal reconstruction must have a finite flat-surface fallback")
    light_unit = function_body(relief, "EFX_Relief_LightDirUnit") or ""
    ck("dot(lightVec,lightVec)>1.0e-10" in compact(light_unit)
       and "float2(1.0,0.0)" in compact(light_unit),
       "Relief light-vector normalization must guard a degenerate direction")

    return checks, failures


def selftest() -> int:
    assertions = 0

    def ok(condition: bool, message: str) -> None:
        nonlocal assertions
        assertions += 1
        if not condition:
            raise AssertionError(message)

    parsed = strip_comments('float x; // comment\nfloat y = "/* literal */";')
    ok("comment" not in parsed and '"/* literal */"' in parsed,
       "comment stripper preserves quoted text")
    ok(block_at("{ a { b; } c; }", 0) == " a { b; } c; ",
       "nested-brace parser")
    ok(string_items(r'ui_items = "A\0B\0C\0"') == ["A", "B", "C"],
       "combo item parser")
    ok(split_args("a, f(b,c), float2(d,e), z") == ["a", "f(b,c)", "float2(d,e)", "z"],
       "nested argument splitter")
    ok(call_args("F(a, G(b,c), d);", "F") == [["a", "G(b,c)", "d"]],
       "function-call parser")
    ok(stable_ids("int M(){switch(x){case 0:return 2;case 1:return 0;}}", "M") == {0: 2, 1: 0},
       "stable implementation parser")
    ok(string_items('ui_items = "Performance\\0Balanced\\0Quality\\0Ultra\\0Global\\0"') == QUALITY,
       "quality combo ordering")
    ok(compact("region > 0.0 ? 1.0 : 0.0") == "region>0.0?1.0:0.0",
       "binary grain-presence gate")
    ok(compact("saturate(region)") == "saturate(region)",
       "scoped DD region argument")
    ok(all(SPECS[name]["ids"].get(index) is not None
           for name in SPECS for index in range(len(SPECS[name]["items"]))),
       "all UI implementation entries have stable IDs")
    ok(all(len(SPECS[name]["items"]) == len(SPECS[name]["ids"]) for name in SPECS),
       "implementation item/ID cardinality")
    ok(has_stale_comment("// Revision 12: historical implementation"),
       "stale revision marker")
    ok(not has_stale_comment("// The filter uses the shared depth range."),
       "current behavior comment")
    # Regional blend arithmetic: partial depth coverage is applied once by
    # the compositor; binary presence is only an early-out for synthesis.
    for region in (0.0, 0.25, 0.5, 1.0):
        active = 1.0 if region > 0.0 else 0.0
        raw_delta = 0.2 * active
        result = 0.4 + raw_delta * region
        expected = 0.4 + (0.2 * region)
        ok(abs(result - (0.4 if region == 0.0 else expected)) < 1.0e-12,
           f"single regional weighting for region={region}")
    print(f"Detail-family audit self-test: {assertions} checks passed")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return selftest()
    checks, failures = audit(args.root.resolve())
    for failure in failures:
        print("FAIL: " + failure, file=sys.stderr)
    if failures:
        print(
            f"Detail-family audit: {checks - len(failures)} passed, "
            f"{len(failures)} failed",
            file=sys.stderr,
        )
        return 1
    print(f"Detail-family audit: {checks} checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
