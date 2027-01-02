#!/usr/bin/env python3
"""Deterministic source-contract audit for the EchelonFX Cinematic family.

Run from the repository root or any working directory:
    python qa/plugins/tools/reshade-shader-harness/scripts/audit-cinematic-family.py [--root CODEBASE_ROOT]
    python qa/plugins/tools/reshade-shader-harness/scripts/audit-cinematic-family.py --self-test

This source audit complements the existing compiler, permutation, resource and
rendered-image harness. It does not claim shader compilation or visual parity.
"""
from __future__ import annotations

import argparse
import math
import json
import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[5]
QUALITY = ["Performance", "Balanced", "Quality", "Ultra", "Global"]
RT_IMPLEMENTATIONS = [
    "Screen-Space Path March",
    "Exponential-Stride Path March",
    "Long-Range Scatter Rays",
    "Hybrid Screen-Space + Volumetric",
    "Volumetric Path Tracing",
]
RT_STABLE_IDS = {0: 0, 1: 1, 2: 2, 3: 4, 4: 3}
CA_STABLE_IDS = {0: 0, 1: 1, 2: 2, 3: 5, 4: 3, 5: 4}

# Zero-based, inclusive technique-pass lifetimes. Intervals span from the
# first pass that writes or reads persistent input to the final same-frame
# consumer; this is the resource-policy estimator's peak-live contract.
RESOURCE_LIFETIMES: dict[str, dict[str, tuple[int, int]]] = {
    "EchelonFX_DepthOfField": {
        "EFX_DOF_FocusTex": (0, 5),
        "EFX_DOF_FocusStoreTex": (0, 1),
        "EFX_DOF_CoCTileTex": (2, 4),
        "EFX_DOF_NearLayerTex": (3, 5),
        "EFX_DOF_FarLayerTex": (4, 5),
    },
    "EchelonFX_AdaptiveLens": {
        "EFX_AL_AlInTex": (5, 40),
        "EFX_AL_AlOutTex": (6, 29),
        "EFX_AL_FlareTex1": (0, 40),
        "EFX_AL_FlareTex2": (4, 32),
        "EFX_AL_AnamTexA": (2, 40),
        "EFX_AL_AnamorphicTableTex": (1, 2),
        "EFX_AL_AnamTexB": (3, 30),
        "EFX_AL_ShaftCoarseTex": (33, 34),
        "EFX_AL_ShaftPivotTex": (34, 40),
        "EFX_AL_ShaftPivotHistTex": (34, 35),
        "EFX_AL_ShaftCurrentTex": (36, 40),
        "EFX_AL_VignetteHistoryMetaTex": (37, 38),
        "EFX_AL_MotionPreviousTex": (37, 39),
        "EFX_AL_MotionMetricTex": (37, 40),
    },
    "EchelonFX_VolumetricFog": {
        "EFX_Fog_HalfDepthGuide": (0, 2),
        "EFX_Fog_HalfLayer": (0, 2),
        "EFX_Fog_QuarterDepthGuide": (1, 2),
        "EFX_Fog_QuarterLayer": (1, 2),
        "EchelonFX_Fog_USRR_History": (3, 5),
        "EchelonFX_Fog_USRR_HistoryMeta": (3, 5),
        "EchelonFX_Fog_History": (2, 6),
    },
    "EchelonFX_VolumetricDust": {
        "EFX_Dust_HalfDepthGuide": (0, 2),
        "EFX_Dust_HalfHazeLayer": (0, 2),
        "EFX_Dust_QuarterDepthGuide": (1, 2),
        "EFX_Dust_QuarterHazeLayer": (1, 2),
        "EFX_Dust_MoteTex": (2, 2),
        "EFX_Dust_MoteNormalTex": (2, 2),
        "EchelonFX_Dust_USRR_History": (3, 5),
        "EchelonFX_Dust_USRR_HistoryMeta": (3, 5),
        "EchelonFX_Dust_History": (2, 6),
    },
}

EFFECTS: dict[str, dict[str, Any]] = {
    "DepthOfField": {
        "file": "Cinematic/EchelonFX_DepthOfField.fx",
        "technique": "EchelonFX_DepthOfField",
        "passes": ["FocusSolve", "FocusStore", "CoCTile", "NearLayer", "FarLayer", "Composite"],
        "selectors": {
            "EFX_DOF_Implementation": [
                "Fast Defocus", "Foreground/Background Separated",
                "Soft Circle of Confusion", "Polygonal Bokeh",
                "Anamorphic Bokeh", "Physically-based Bokeh",
            ],
            "EFX_DOF_Quality": QUALITY,
            "EFX_DOF_CA": [
                "None", "RGB Shift", "Radial Zoom",
                "Lens Profile", "Spectral Dispersion", "Spectral Fringe",
            ],
        },
        "prefix": "EFX_DOF_",
        "overrides": ["Blend", "Grain", "Depth", "CA", "DD"],
        "ca_map": "EFX_DOF_CA_Stable",
        "profiles": {
            "Performance": {"tapCount": 5},
            "Balanced": {"tapCount": 9},
            "Quality": {"tapCount": 13},
            "Ultra": {"tapCount": 21},
        },
    },
    "AdaptiveLens": {
        "file": "Cinematic/EchelonFX_AdaptiveLens.fx",
        "technique": "EchelonFX_AdaptiveLens",
        "passes": [
            "AnamorphicSource", "AnamorphicKernelTable", "AnamorphicStreak", "AnamorphicSoftness",
            "ChapmanSource", "AmbientDirtBrightPass",
            "AmbientDirtH1", "AmbientDirtV1", "AmbientDirtH2", "AmbientDirtV2",
            "AmbientDirtH3", "AmbientDirtV3", "AmbientDirtH4", "AmbientDirtV4",
            "AmbientDirtH5", "AmbientDirtV5", "AmbientDirtH6", "AmbientDirtV6",
            "AmbientDirtH7", "AmbientDirtV7", "AmbientDirtH8", "AmbientDirtV8",
            "AmbientDirtH9", "AmbientDirtV9", "AmbientDirtH10", "AmbientDirtV10",
            "AmbientDirtH11", "AmbientDirtV11", "AmbientDirtH12", "AmbientDirtV12",
            "FlarePass0", "FlareBlurV", "FlareBlurH",
            "ShaftCoarse", "ShaftTrack", "ShaftSavePivot",
            "ShaftResolve", "VignetteMotionResponse", "VignetteHistoryMeta",
            "VignetteMotionHistory", "AdaptiveLens",
        ],
        "selectors": {
            "EFX_AL_Quality": QUALITY,
            "EFX_AL_CA": [
                "None", "RGB Shift", "Radial Zoom",
                "Spectral Dispersion", "Spectral Fringe", "Lens Profile",
            ],
        },
        "prefix": "EFX_AL_",
        "overrides": ["Blend", "Grain", "Depth", "CA", "DD"],
        "profiles": {
            "Performance": {
                "sourceMaskTaps": 1, "shaftZoomTaps": 9,
                "highlightBaseDepthSamples": 4,
            },
            "Balanced": {
                "sourceMaskTaps": 5, "shaftZoomTaps": 13,
                "highlightBaseDepthSamples": 4,
            },
            "Quality": {
                "sourceMaskTaps": 9, "shaftZoomTaps": 17,
                "highlightBaseDepthSamples": 8,
            },
            "Ultra": {
                "sourceMaskTaps": 13, "shaftZoomTaps": 21,
                "highlightBaseDepthSamples": 8,
            },
        },
    },
    "VolumetricFog": {
        "file": "Cinematic/EchelonFX_VolumetricFog.fx",
        "technique": "EchelonFX_VolumetricFog",
        "passes": ["FogEstimateHalf", "FogEstimateQuarter", "FogUSRRLayer", "FogUSRRResolve", "FogUSRRComposite", "FogUSRRStore", "FogHistoryStore"],
        "selectors": {
            "EFX_Fog_Resolution": ["Full", "Half", "Quarter", "Global"],
            "EFX_Fog_Implementation": [
                "Distance Fog", "Homogeneous Fog", "Depth Band Fog", "Scattered Fog",
            ],
            "EFX_Fog_Quality": QUALITY,
            "EFX_Fog_RTImplementation": RT_IMPLEMENTATIONS,
        },
        "prefix": "EFX_Fog_",
        "overrides": ["Blend", "Grain", "Depth", "RT", "AS", "DD"],
        "rt_map": "EFX_Fog_RTImplementation_Stable",
        "profiles": {
            "Performance": {"samples": 4},
            "Balanced": {"samples": 8},
            "Quality": {"samples": 12},
            "Ultra": {"samples": 16},
        },
    },
    "VolumetricDust": {
        "file": "Cinematic/EchelonFX_VolumetricDust.fx",
        "technique": "EchelonFX_VolumetricDust",
        "passes": ["DustEstimateHalf", "DustEstimateQuarter", "DustUSRRLayer", "DustUSRRResolve", "DustUSRRComposite", "DustUSRRStore", "DustHistoryStore"],
        "selectors": {
            "EFX_Dust_Resolution": ["Full", "Half", "Quarter", "Global"],
            "EFX_Dust_Implementation": [
                "Dust Haze", "Dust Motes", "Haze + Motes (Composite)",
            ],
            "EFX_Dust_Quality": QUALITY,
            "EFX_Dust_RTImplementation": RT_IMPLEMENTATIONS,
        },
        "prefix": "EFX_Dust_",
        "overrides": ["Blend", "Grain", "Depth", "RT", "AS", "DD"],
        "rt_map": "EFX_Dust_RTImplementation_Stable",
        "profiles": {
            "Performance": {"steps": 8},
            "Balanced": {"steps": 12},
            "Quality": {"steps": 16},
            "Ultra": {"steps": 20},
        },
    },
}

DEPENDENCIES = [
    "Core/EchelonFX_VolumetricCore.fxh",
    "Core/EchelonFX_VolumetricFogCore.fxh",
    "Core/EchelonFX_VolumetricDustCore.fxh",
    "Core/EchelonFX_VolumetricDepthLight.fxh",
    "Core/EchelonFX_RayTracingVolumetric.fxh",
    "Core/EchelonFX_CameraProjection.fxh",
    "Core/EchelonFX_RadianceReservoir.fxh",
    "Core/EchelonFX_RayTracingSpatial.fxh",
    "Core/EchelonFX_LightShaftCore.fxh",
]


def strip_comments(source: str) -> str:
    """Remove comments without altering quoted strings or line positions."""
    return re.sub(
        r'("(?:\\.|[^"\\])*")|(/\*[\s\S]*?\*/|//[^\r\n]*)',
        lambda match: match.group(1) if match.group(1) is not None
        else re.sub(r"[^\r\n]", " ", match.group(2)),
        source,
    )


def comment_hygiene_issues(source: str) -> list[int]:
    """Return lines containing stale compiler IDs or malformed repeated markers."""
    return [
        line_number
        for line_number, line in enumerate(source.splitlines(), 1)
        if re.search(r"\bX(?:3511|3556|3570)\b", line)
        or re.search(r"//[^\r\n]*\s{2,}//", line)
    ]


def braced_body(source: str, start: int) -> str:
    """Extract a balanced brace block while respecting quoted strings."""
    opening = source.find("{", start)
    if opening < 0:
        return ""
    depth = 0
    quoted = escaped = False
    for index in range(opening, len(source)):
        char = source[index]
        if quoted:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quoted = False
            continue
        if char == '"':
            quoted = True
        elif char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return source[opening:index + 1]
    return ""


def renderer_specialized_branch(source: str, condition: str) -> bool:
    """Require D3D9 flattening and a modern coherent branch for one uniform predicate."""
    pattern = re.compile(
        r"#if\s+EFX_API_D3D9\s*"
        r"\[flatten\]\s*#else\s*\[branch\]\s*#endif\s*"
        r"if\s*\(" + re.escape(condition) + r"\s*\)"
    )
    return pattern.search(source) is not None


def parse_uniforms(source: str) -> dict[str, tuple[str, str]]:
    """Read uniforms with defaults without crossing declaration boundaries.

    Hidden ReShade source uniforms often end in '>;' rather than '> = value;'.
    A single lazy '<...>' regex can accidentally consume their following
    declarations. This scanner respects quoted metadata strings and only
    records a declaration when its own closing '>' is followed by '='.
    """
    code = strip_comments(source)
    declarations: dict[str, tuple[str, str]] = {}
    starts = re.finditer(r"\buniform\s+\w+\s+(?P<name>\w+)\s*<", code)
    for match in starts:
        opening = match.end() - 1
        closing = -1
        quoted = escaped = False
        for index in range(opening + 1, len(code)):
            char = code[index]
            if quoted:
                if escaped:
                    escaped = False
                elif char == "\\":
                    escaped = True
                elif char == '"':
                    quoted = False
                continue
            if char == '"':
                quoted = True
            elif char == ">":
                closing = index
                break
        if closing < 0:
            continue
        cursor = closing + 1
        while cursor < len(code) and code[cursor].isspace():
            cursor += 1
        if cursor >= len(code) or code[cursor] != "=":
            continue
        value_start = cursor + 1
        while value_start < len(code) and code[value_start].isspace():
            value_start += 1
        terminator = code.find(";", value_start)
        if terminator < 0:
            continue
        name = match.group("name")
        declarations[name] = (code[opening + 1:closing], code[value_start:terminator].strip())
    return declarations


def metadata_string(metadata: str, key: str) -> str:
    """Decode concatenated quoted ReShade metadata values such as ui_items."""
    match = re.search(
        r"\b" + re.escape(key) +
        r"\s*=\s*((?:\"(?:\\.|[^\"\\])*\"\s*)+);",
        metadata,
        re.S,
    )
    if not match:
        return ""
    decoded = "".join(re.findall(r'"((?:\\.|[^"\\])*)"', match.group(1), re.S))
    return (
        decoded.replace(r"\0", "\0")
        .replace(r"\n", "\n")
        .replace(r"\t", "\t")
        .replace(r"\"", '"')
        .replace(r"\\", "\\")
    )


def metadata_number(metadata: str, key: str) -> float | None:
    """Read a numeric ReShade metadata value such as ui_min or ui_step."""
    match = re.search(
        r"\b" + re.escape(key) + r"\s*=\s*"
        r"([-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?)",
        metadata,
    )
    return float(match.group(1)) if match else None


def selector_items(metadata: str) -> list[str] | None:
    encoded = metadata_string(metadata, "ui_items")
    return [item for item in encoded.split("\0") if item] if encoded else None


def texture_pool_flag(source: str, texture_name: str) -> bool | None:
    """Return a texture's explicit ReShade pooled annotation."""
    code = strip_comments(source)
    match = re.search(
        r"\btexture(?:1D|2D|3D|Cube)?\s+" + re.escape(texture_name)
        + r"\s*(?P<attributes><[^>]*>)?\s*\{[^}]*\}\s*;",
        code,
        re.S,
    )
    if not match:
        return None
    pooled = re.search(
        r"\bpooled\s*=\s*(true|false)\s*;",
        match.group("attributes") or "",
        re.I,
    )
    return pooled.group(1).lower() == "true" if pooled else None


def texture_descriptors(source: str) -> dict[str, dict[str, Any]]:
    """Read texture format and pooling metadata from direct effect declarations."""
    code = strip_comments(source)
    descriptors: dict[str, dict[str, Any]] = {}
    pattern = re.compile(
        r"\btexture(?:1D|2D|3D|Cube)?\s+(?P<name>[A-Za-z_]\w*)\s*"
        r"(?P<attributes><[^>]*>)?\s*\{",
        re.S,
    )
    for match in pattern.finditer(code):
        body = braced_body(code, match.start())
        if not body:
            continue
        format_match = re.search(r"\bFormat\s*=\s*([A-Za-z_]\w*)", body, re.I)
        pooled_match = re.search(
            r"\bpooled\s*=\s*(true|false)\s*;",
            match.group("attributes") or "",
            re.I,
        )
        descriptors[match.group("name")] = {
            "format": format_match.group(1).upper() if format_match else None,
            "pooled": pooled_match.group(1).lower() == "true" if pooled_match else False,
        }
    return descriptors


def ambient_dirt_texel_contract_issues(source: str) -> list[str]:
    """Ensure ambient-dirt offsets match the integer dimensions of both 1/16 targets."""
    code = strip_comments(source)
    issues: list[str] = []

    for texture_name in ("EFX_AL_AlInTex", "EFX_AL_AlOutTex"):
        match = re.search(
            r"\btexture(?:1D|2D|3D|Cube)?\s+" + re.escape(texture_name)
            + r"\s*(?:<[^>]*>)?\s*\{(?P<body>[^}]*)\}\s*;",
            code,
            re.S,
        )
        if not match:
            issues.append(f"{texture_name}: texture declaration is missing")
            continue
        body = match.group("body")
        for axis, dimension in (("Width", "BUFFER_WIDTH"), ("Height", "BUFFER_HEIGHT")):
            if not re.search(
                r"\b" + axis + r"\s*=\s*" + dimension + r"\s*/\s*16\s*;",
                body,
            ):
                issues.append(
                    f"{texture_name}: {axis} must use the same integer / 16 dimension as its texel offset"
                )

    macro = re.search(
        r"^\s*#define\s+EFX_AL_AL_TEXEL\s+(?P<value>.+)$",
        code,
        re.M,
    )
    expected = (
        "float2(1.0/max((float)(BUFFER_WIDTH/16),1.0),"
        "1.0/max((float)(BUFFER_HEIGHT/16),1.0))"
    )
    actual = re.sub(r"\s+", "", macro.group("value")) if macro else ""
    if actual != expected:
        issues.append(
            "EFX_AL_AL_TEXEL must use reciprocal integer target dimensions for both axes"
        )
    return issues


def kernel_texel1_read_contract_issues(source: str, function_names: tuple[str, ...]) -> list[str]:
    """Reject unused Framework depth-presence reads in shaders that do not gate depth."""
    code = strip_comments(source)
    issues: list[str] = []
    for function_name in function_names:
        signature = f"void {function_name}("
        start = code.find(signature)
        body = braced_body(code, start) if start >= 0 else ""
        if start < 0:
            issues.append(f"{function_name}: shader function is missing")
        elif re.search(r"EFX_Kernel_Texel\s*\(\s*1\s*\)", body):
            issues.append(
                f"{function_name}: texel 1 is unused by this shader and must not be fetched"
            )
    return issues


def usrr_local_postprocess_contract_issues(source: str, prefix: str) -> list[str]:
    """Require USRR reuse to be disabled only by functionally active local processing."""
    code = strip_comments(source)
    prefix = prefix.rstrip("_")
    signature = f"float4 {prefix}_USRRLayerPS("
    start = code.find(signature)
    body = braced_body(code, start) if start >= 0 else ""
    normalized = re.sub(r"\s+", " ", body)
    required = (
        f"const bool localGrainActive = {prefix}_OverrideGrain && {prefix}_Grain > 0 && {prefix}_GrainAmount > 0.0;",
        f"const bool localDDActive = {prefix}_OverrideDD && (({prefix}_DebandMode > 0 && {prefix}_DebandStrength > 0.0) || ({prefix}_DitherMode > 0 && {prefix}_DitherStrength > 0.0));",
        "const bool localPostProcess = localGrainActive || localDDActive;",
    )
    return [fragment for fragment in required if fragment not in normalized]


def technique_passes(source: str, technique: str) -> list[str]:
    """Return the technique's declared passes in execution order."""
    code = strip_comments(source)
    match = re.search(r"\btechnique\s+" + re.escape(technique) + r"\b", code)
    if not match:
        return []
    return re.findall(
        r"^\s*pass\s+([A-Za-z_]\w*)\s*\{",
        braced_body(code, match.start()),
        re.M,
    )


def stable_mapping(source: str, function_name: str) -> dict[int, int] | None:
    """Read explicit UI-index to internal implementation-ID mappings."""
    code = strip_comments(source)
    match = re.search(r"\bint\s+" + re.escape(function_name) + r"\s*\(\s*\)", code)
    if not match:
        return None
    body = braced_body(code, match.start())
    return {
        int(source_id): int(internal_id)
        for source_id, internal_id in re.findall(
            r"\bcase\s+(\d+)\s*:\s*return\s+(\d+)\s*;", body
        )
    }


def profiles_are_monotonic(profiles: dict[str, Any]) -> bool:
    """Verify declared tap/sample/step work does not fall at higher tiers."""
    tiers = ["Performance", "Balanced", "Quality", "Ultra"]
    if not all(isinstance(profiles.get(tier), dict) for tier in tiers):
        return False
    shared = set.intersection(*(set(profiles[tier]) for tier in tiers))
    for key in shared:
        values = [profiles[tier][key] for tier in tiers]
        if all(isinstance(value, (int, float)) and not isinstance(value, bool)
               for value in values):
            if re.search(r"(tap|sample|ray|step|count|budget)", key, re.I):
                if any(after < before for before, after in zip(values, values[1:])):
                    return False
    return True


def fog_height_mask_reference(height: float, screen_y: float, boundary_offset: float = 0.0) -> float:
    """CPU reference for the top-origin Fog Height opacity gradient.

    Height zero is the exact no-mask default. Positive values fade opacity
    smoothly from zero at the top edge to full fog below the selected extent.
    """
    h = min(max(float(height), 0.0), 1.0)
    y = min(max(float(screen_y), 0.0), 1.0)
    if h <= 0.0:
        return 1.0
    fade_end = min(max(h * (1.0 + boundary_offset), 1.0e-6), 1.0)
    t = min(max(y / fade_end, 0.0), 1.0)
    return t * t * (3.0 - 2.0 * t)


def fog_density_reference(density: float, humidity: float) -> float:
    """CPU reference for the Fog Density + Humidity baseline-floor contract."""
    base_density = max(float(density), 0.0)
    humidity_floor = min(max(float(humidity), 0.0), 1.0) * 0.10
    return base_density + humidity_floor


def run_audit(root: Path) -> tuple[int, list[str]]:
    base = root / "Shaders" / "EchelonFX"
    checks = 0
    findings: list[str] = []
    sources: dict[str, str] = {}

    def check(condition: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not condition:
            findings.append(message)

    # Shared mouse/depth/normal inputs used by the two cinematic volume effects.
    spatial_path = base / "Core" / "EchelonFX_RayTracingSpatial.fxh"
    camera_projection_path = base / "Core" / "EchelonFX_CameraProjection.fxh"
    try:
        spatial_source = spatial_path.read_text(encoding="utf-8")
        camera_projection_source = camera_projection_path.read_text(encoding="utf-8")
    except OSError as exc:
        check(False, f"shared depth-aware cursor projection unavailable: {exc}")
        spatial_source = ""
        camera_projection_source = ""
    spatial_code = strip_comments(spatial_source)
    camera_projection_code = strip_comments(camera_projection_source)
    check(
        'source = "mousepoint"' in camera_projection_code
        and 'source = "mousedelta"' in camera_projection_code
        and "EFX_Spatial_HybridMouseSurface" in spatial_code
        and "EFX_Spatial_HybridMouseOffsetPerDepthRefined" in spatial_code
        and "if (refine > 0.0)" in spatial_code
        and "EFX_Spatial_HybridMouseOffsetPerDepth(" not in spatial_code
        and "cursorUV - float2(px.x * 2.0, 0.0)" in spatial_code
        and "EFX_RT_NormalFromPositions(" in spatial_code
        and "EFX_SampleDepth(" in spatial_code
        and "dot(cursorNormal, movedRay)" in spatial_code,
        "shared hybrid cursor projection must combine ReShade mouse position/delta with depth-derived surface normals and guarded ray/plane intersection",
    )

    try:
        policy_doc = json.loads((base / "resource-policy.json").read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        check(False, f"resource-policy.json cannot be read: {exc}")
        policy_doc = {"effects": []}
    policies = {
        item.get("id"): item for item in policy_doc.get("effects", [])
        if isinstance(item, dict)
    }

    for name, spec in EFFECTS.items():
        try:
            source = (base / spec["file"]).read_text(encoding="utf-8")
        except OSError as exc:
            check(False, f"{name}: source unavailable: {exc}")
            continue
        sources[name] = source
        code = strip_comments(source)
        meta_comment_lines = [
            line_number
            for line_number, line in enumerate(source.splitlines(), 1)
            if line.lstrip().startswith("//")
            and re.search(r"\b(?:Task|Round|Revision)\b", line)
        ]
        check(
            not meta_comment_lines,
            f"{name}: shader comments must not retain task/round/revision metadata: {meta_comment_lines[:8]}",
        )
        malformed_comment_lines = comment_hygiene_issues(source)
        check(
            not malformed_comment_lines,
            f"{name}: comments must not retain compiler diagnostic IDs or repeated markers: {malformed_comment_lines[:8]}",
        )
        source_path = base / spec["file"]
        unresolved_includes = []
        for include in re.findall(r'^\s*#include\s+"([^"]+)"', code, re.M):
            if include in {"ReShade.fxh", "ReShadeUI.fxh"}:
                continue
            if not (source_path.parent / include).is_file():
                unresolved_includes.append(include)
        check(
            not unresolved_includes,
            f"{name}: unresolved direct includes: {unresolved_includes}",
        )
        uniforms = parse_uniforms(source)

        labelled = {
            uniform: metadata for uniform, (metadata, _default) in uniforms.items()
            if re.search(r"\bui_label\s*=", metadata)
        }
        missing = [
            uniform for uniform, metadata in labelled.items()
            if not metadata_string(metadata, "ui_tooltip")
        ]
        too_wide = [
            (uniform, line_number, len(line))
            for uniform, metadata in labelled.items()
            for line_number, line in enumerate(
                metadata_string(metadata, "ui_tooltip").splitlines(), 1
            )
            if len(line) > 80
        ]
        check(bool(labelled) and not missing,
              f"{name}: labelled controls without tooltips: {missing[:8]}")
        check(not too_wide,
              f"{name}: tooltip lines exceed 80 characters: {too_wide[:8]}")
        # These Framework stages are full-screen and run before this effect.
        # A local override adds processing only inside the effect region.
        prefix = spec["prefix"]
        if "Grain" in spec["overrides"]:
            grain = metadata_string(uniforms[prefix + "OverrideGrain"][0], "ui_tooltip")
            check(
                "after the Framework's full-screen grain pass." in grain,
                f"{name}: Film Grain tooltip must describe the local regional stage as additional to Framework grain",
            )
        if "DD" in spec["overrides"]:
            dd = metadata_string(uniforms[prefix + "OverrideDD"][0], "ui_tooltip")
            check(
                "after the Framework's full-screen pass." in dd,
                f"{name}: Debanding/Dithering tooltip must describe the local regional stage as additional to Framework DD",
            )
        if "CA" in spec["overrides"]:
            ca = metadata_string(uniforms[prefix + "OverrideCA"][0], "ui_tooltip")
            check(
                "after the Framework's full-screen CA pass." in ca,
                f"{name}: Chromatic Aberration tooltip must describe the local regional stage as additional to Framework CA",
            )

        functional_controls = {
            uniform: metadata for uniform, metadata in labelled.items()
            if metadata_string(metadata, "ui_label").strip()
        }
        unreferenced_controls = [
            uniform for uniform in functional_controls
            if len(re.findall(r"\b" + re.escape(uniform) + r"\b", code)) <= 1
        ]
        check(
            not unreferenced_controls,
            f"{name}: labelled controls without a shader-code consumer: {unreferenced_controls[:8]}",
        )
        numeric_control_issues = []
        for uniform, (metadata, default) in uniforms.items():
            if uniform not in functional_controls:
                continue
            minimum = metadata_number(metadata, "ui_min")
            maximum = metadata_number(metadata, "ui_max")
            step = metadata_number(metadata, "ui_step")
            if minimum is not None and maximum is not None and minimum > maximum:
                numeric_control_issues.append((uniform, "ui_min exceeds ui_max"))
            if step is not None and step <= 0.0:
                numeric_control_issues.append((uniform, "ui_step must be positive"))
            if minimum is not None and maximum is not None:
                if re.fullmatch(r"[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?", default):
                    value = float(default)
                    if value < minimum or value > maximum:
                        numeric_control_issues.append(
                            (uniform, f"default {value} is outside [{minimum}, {maximum}]")
                        )
        check(
            not numeric_control_issues,
            f"{name}: invalid slider ranges, steps or numeric defaults: {numeric_control_issues[:8]}",
        )

        pass_names = technique_passes(source, spec["technique"])
        check(pass_names == spec["passes"],
              f"{name}: technique pass order/count changed: {pass_names}")

        technique_match = re.search(
            r"\btechnique\s+" + re.escape(spec["technique"]) + r"\b", code
        )
        technique_open = (
            code.find("{", technique_match.start())
            if technique_match is not None else -1
        )
        technique_header = (
            code[technique_match.start():technique_open]
            if technique_match is not None and technique_open >= 0 else ""
        )
        technique_tooltip = metadata_string(technique_header, "ui_tooltip")
        wide_technique_lines = [
            (line_number, len(line))
            for line_number, line in enumerate(technique_tooltip.splitlines(), 1)
            if len(line) > 68
        ]
        check(
            bool(technique_tooltip.strip()) and not wide_technique_lines,
            f"{name}: technique tooltip must be present and keep lines within 68 characters: {wide_technique_lines[:4]}",
        )

        for uniform, expected in spec["selectors"].items():
            declaration = uniforms.get(uniform)
            actual = selector_items(declaration[0]) if declaration else None
            check(actual == expected,
                  f"{name}: selector item order changed for {uniform}: {actual}")

        # Combo order is already checked above. Also prove that every main
        # Implementation option reaches the intended shader path; successful
        # compilation alone cannot detect a selector value that falls through
        # to the wrong algorithm.
        if name == "DepthOfField":
            hole_fill_decl = uniforms.get("EFX_DOF_ForegroundHoleFill")
            hole_filter_start = code.find("float4 EFX_DOF_FilterLayer(")
            hole_filter_body = braced_body(code, hole_filter_start) if hole_filter_start >= 0 else ""
            hole_accumulate_start = code.find("void EFX_DOF_Accumulate(")
            hole_accumulate_body = braced_body(code, hole_accumulate_start) if hole_accumulate_start >= 0 else ""
            hole_composite_start = code.find("float4 EFX_DOF_CompositePS(")
            hole_composite_body = braced_body(code, hole_composite_start) if hole_composite_start >= 0 else ""
            check(
                hole_fill_decl is not None
                and metadata_string(hole_fill_decl[0], "ui_label") == "Foreground Hole Fill"
                and metadata_string(hole_fill_decl[0], "ui_category") == "Depth of Field"
                and metadata_number(hole_fill_decl[0], "ui_min") == 0.0
                and metadata_number(hole_fill_decl[0], "ui_max") == 1.0
                and hole_fill_decl[1] == "0.0",
                "Depth of Field foreground hole fill must be opt-in, bounded and zero-default",
            )
            check(
                bool(hole_filter_body) and bool(hole_accumulate_body) and bool(hole_composite_body)
                and "holeFillRequested" in hole_filter_body
                and "const bool fillOnly = holeFillRequested && depthAware" in hole_filter_body
                and "nearFillWeight >= 0.998 && layerGate <= 0.002" in hole_filter_body
                and "ctx.fillOnly = fillOnly;" in hole_filter_body
                and "w = ctx.fillOnly" in hole_accumulate_body
                and "tapGate" in hole_accumulate_body
                and "const bool holeFillActive = EFX_DOF_Implementation != 0" in hole_composite_body
                and "EFX_DOF_ForegroundHoleFill > 0.0" in hole_composite_body
                and "const float farFillScale = holeFillActive" in hole_composite_body
                and ": 1.0;" in hole_composite_body
                and "else if (holeFillActive)" in hole_composite_body
                and "farLayer.a * saturate(EFX_DOF_ForegroundHoleFill) * nearFillWeight" in hole_composite_body
                and "float3 layerColor = lerp(farLayer.rgb, nearLayer.rgb, nearW);" in hole_composite_body
                and "coverage = lerp(farLayer.a, nearLayer.a, nearW);" in hole_composite_body
                and "defocused = lerp(src.rgb, layerColor, saturate(cocGate * coverage));" in hole_composite_body
                and "EFX_DOF_NearBlur" in hole_filter_body
                and "EFX_DOF_FarBlur" in hole_filter_body,
                "Depth of Field hole fill must gather far-field taps only for near centers, use Near Blur radius and composite behind the foreground layer",
            )
            layer_start = code.find("float4 EFX_DOF_FilterLayer(")
            layer_body = braced_body(code, layer_start) if layer_start >= 0 else ""
            check(
                bool(layer_body)
                and all(
                    position >= 0
                    for position in (
                        layer_body.find("if (EFX_DOF_Implementation == 3)"),
                        layer_body.find("else if (EFX_DOF_Implementation == 4)"),
                        layer_body.find("else if (EFX_DOF_Implementation == 5)"),
                        layer_body.find("else if (EFX_DOF_Implementation == 2)"),
                    )
                )
                and "bool hardMode = (EFX_DOF_Implementation == 1);" in layer_body
                and "bool depthAware = (EFX_DOF_Implementation != 0);" in layer_body
                and "ctx.bokehWeight = (EFX_DOF_Implementation == 3 || EFX_DOF_Implementation == 4 || EFX_DOF_Implementation == 5);" in layer_body
                and "EFX_DOF_PolygonLadder(" in layer_body
                and "EFX_DOF_AnamorphicLadder(" in layer_body
                and "if (EFX_DOF_BokehShape != 6)" in layer_body
                and "coverage = ctx.depthAware ? saturate(weightSum / EFX_DOF_LadderExpected(quality)) : centerCoC;" in layer_body,
                "Depth of Field Implementation must map Fast Defocus, separated layers, Soft CoC, Polygonal, Anamorphic and Physical Bokeh to their distinct depth/aperture paths",
            )
        elif name == "VolumetricFog":
            check(
                "EFX_Fog_ScatterBlueNoise" not in uniforms
                and "Blue-Noise Scatter Rotation" not in code
                and "const float2 scatterPixel = floor(uv / ReShade::PixelSize);" in code
                and "const float spiralNoise = EFX_Deband_Hash12(scatterPixel);" in code
                and "EFX_RT_JitterEx(scatterPixel, false, 1)" not in code
                and "const float spiralPhase = spiralNoise * 6.2831853;" in code,
                "Volumetric Fog must use the deterministic hash scatter phase without a Blue-Noise Scatter Rotation control or branch",
            )
            implementation_positions = [
                code.find("if (EFX_Fog_Implementation == 1)"),
                code.find("else if (EFX_Fog_Implementation == 2)"),
                code.find("else if (EFX_Fog_Implementation == 3)"),
            ]
            branch_bodies = [
                braced_body(code, position) if position >= 0 else ""
                for position in implementation_positions
            ]
            distance_else_start = -1
            if implementation_positions[2] >= 0 and branch_bodies[2]:
                tail_start = implementation_positions[2] + len(branch_bodies[2])
                distance_match = re.search(r"\belse\s*\{", code[tail_start:])
                if distance_match is not None:
                    distance_else_start = tail_start + distance_match.start()
            distance_body = (
                braced_body(code, distance_else_start)
                if distance_else_start >= 0 else ""
            )
            check(
                implementation_positions == sorted(implementation_positions)
                and all(branch_bodies)
                and "pow(spanPos, exponent)" in branch_bodies[0]
                and "EFX_DepthBandMask(" in branch_bodies[1]
                and "fogScatteringActive" in branch_bodies[2]
                and "EFX_VCore_ExtinctionTerm(pow(spanPos, fogCurve) * density)" in distance_body,
                "Volumetric Fog Implementation must dispatch Homogeneous, Depth Band and Scattered models explicitly, with Distance Fog as the Beer-Lambert fallback for option 0",
            )
            fog_contrast_controls = (
                ("EFX_Fog_LightingCurve", "Lighting Response Curve", "int", None, None, "0"),
                ("EFX_Fog_ContrastPivotOffset", "Contrast Pivot Offset", "float", -0.25, 0.25, "0.0"),
            )
            for uniform_name, label, kind, minimum, maximum, default in fog_contrast_controls:
                declaration = uniforms.get(uniform_name)
                metadata, actual_default = declaration if declaration else ("", "")
                valid = (
                    declaration is not None
                    and metadata_string(metadata, "ui_label") == label
                    and actual_default == default
                    and metadata_string(metadata, "ui_category") == "Volumetric Fog"
                )
                if uniform_name.endswith("LightingCurve"):
                    valid = valid and selector_items(metadata) == [
                        "Direct Contrast", "Smooth S-Curve", "Rational S-Curve"
                    ]
                else:
                    valid = (
                        valid
                        and metadata_number(metadata, "ui_min") == minimum
                        and metadata_number(metadata, "ui_max") == maximum
                    )
                check(valid, f"Volumetric Fog: {uniform_name} must be neutral, zero-default and in its Lighting subgroup")
            check(
                "EFX_VCore_LightResponseAdvanced(" in code
                and "EFX_Fog_LightingCurve" in code
                and "EFX_Fog_ContrastPivotOffset" in code
                and "EFX_Fog_ShadowToe" not in code
                and "EFX_Fog_HighlightShoulder" not in code,
                "Volumetric Fog must route its lighting response through the shared advanced contrast operator",
            )
        elif name == "VolumetricDust":
            check(
                "EFX_Dust_MarchBlueNoise" not in uniforms
                and "Blue-Noise March Jitter" not in code
                and "const float2 marchPixel = floor(uv / ReShade::PixelSize);" in code
                and "const float marchJitter = EFX_RT_JitterEx(marchPixel, false, 1);" in code
                and "EFX_RT_JitterEx(marchPixel, true" not in code,
                "Volumetric Dust must use the static framework jitter path without a local Blue-Noise March Jitter control or temporal jitter",
            )
            haze_start = code.find("bool enableHaze = false;")
            strength_start = code.find("const float hazeStrength", haze_start)
            deployment = (
                code[haze_start:strength_start]
                if haze_start >= 0 and strength_start > haze_start else ""
            )
            haze_mode = deployment.find("if (EFX_Dust_Implementation == 0)")
            mote_mode = deployment.find("else if (EFX_Dust_Implementation == 1)")
            haze_body = braced_body(deployment, haze_mode) if haze_mode >= 0 else ""
            mote_body = braced_body(deployment, mote_mode) if mote_mode >= 0 else ""
            composite_start = deployment.find("else", mote_mode + len(mote_body)) if mote_mode >= 0 and mote_body else -1
            composite_body = braced_body(deployment, composite_start) if composite_start >= 0 else ""
            estimate_start = deployment.find("if (hazeOnlyEstimate)")
            estimate_body = braced_body(deployment, estimate_start) if estimate_start >= 0 else ""
            check(
                bool(deployment) and bool(haze_body) and bool(mote_body) and bool(composite_body)
                and "enableHaze = true;" in haze_body
                and "enableMote = true;" not in haze_body
                and "enableMote = true;" in mote_body
                and "enableHaze = true;" not in mote_body
                and "enableHaze = true;" in composite_body
                and "enableMote = true;" in composite_body
                and bool(estimate_body)
                and "enableHaze = true;" in estimate_body
                and "enableMote = false;" in estimate_body
                and "const float hazeStrength = enableHaze ?" in code
                and "const float moteStrength = enableMote ?" in code,
                "Volumetric Dust Implementation must map Haze, Motes and Composite to the correct element flags, while reduced haze estimation suppresses motes",
            )
            for element, category in (("Haze", "Dust Haze"), ("Mote", "Dust Mote")):
                prefix = f"EFX_Dust_{element}_"
                controls = (
                    ("LightingCurve", "Lighting Response Curve", "int", None, None, "0"),
                    ("ContrastPivotOffset", "Contrast Pivot Offset", "float", -0.25, 0.25, "0.0"),
                )
                for suffix, label, kind, minimum, maximum, default in controls:
                    uniform_name = prefix + suffix
                    declaration = uniforms.get(uniform_name)
                    metadata, actual_default = declaration if declaration else ("", "")
                    valid = (
                        declaration is not None
                        and metadata_string(metadata, "ui_label") == label
                        and actual_default == default
                        and metadata_string(metadata, "ui_category") == category
                    )
                    if suffix == "LightingCurve":
                        valid = valid and selector_items(metadata) == [
                            "Direct Contrast", "Smooth S-Curve", "Rational S-Curve"
                        ]
                    else:
                        valid = (
                            valid
                            and metadata_number(metadata, "ui_min") == minimum
                            and metadata_number(metadata, "ui_max") == maximum
                        )
                    check(valid, f"Volumetric Dust: {uniform_name} must be neutral, zero-default and in its Lighting subgroup")
            dust_coarse_start = code.find("bool EFX_Dust_CoarseHazeAllowed()")
            dust_coarse_body = braced_body(code, dust_coarse_start) if dust_coarse_start >= 0 else ""
            dust_core_start = code.find("float4 EFX_Dust_CompositeCore(")
            dust_core_body = braced_body(code, dust_core_start) if dust_core_start >= 0 else ""
            dust_layer_start = code.find("float4 EFX_Dust_USRRLayerPS(")
            dust_layer_body = braced_body(code, dust_layer_start) if dust_layer_start >= 0 else ""
            coarse_replace_pos = dust_core_body.find("if (useReducedHaze)")
            grain_pos = dust_core_body.find("EFX_Kernel_FilmGrainDelta(")
            dd_pos = dust_core_body.find("EFX_Kernel_DebandDitherScoped(")
            check(
                bool(dust_coarse_body) and bool(dust_core_body) and bool(dust_layer_body)
                and "EFX_Dust_OverrideGrain" not in dust_coarse_body
                and "EFX_Dust_OverrideDD" not in dust_coarse_body
                and 0 <= coarse_replace_pos < grain_pos < dd_pos
                and "localPostProcess = localGrainActive || localDDActive" in dust_layer_body
                and "&& !localPostProcess && blendMode == 0" in dust_layer_body,
                "Volumetric Dust coarse Haze must remain compatible with full-resolution local Grain/DD; only reservoir reuse is disabled by source-dependent local post-processing",
            )
            check(
                code.count("EFX_VCore_LightResponseAdvanced(") == 2
                and "EFX_Dust_Haze_LightingCurve" in code
                and "EFX_Dust_Mote_LightingCurve" in code
                and code.count("EFX_Dust_Haze_ContrastPivotOffset,\n                    0.0, 0.0)") == 1
                and "EFX_Dust_Haze_ShadowToe" not in code
                and "EFX_Dust_Haze_HighlightShoulder" not in code
                and "EFX_Dust_Mote_ShadowToe" not in code
                and "EFX_Dust_Mote_HighlightShoulder" not in code
                and "hazeBrightGate = EFX_VCore_ContrastResponse(EFX_VCore_BrightnessGate" in code
                and "legacy" in metadata_string(uniforms["EFX_Dust_Haze_LightingContrast"][0], "ui_tooltip").lower(),
                "Volumetric Dust must use advanced contrast for Haze/Mote radiance with the shared-core shadow toe and highlight shoulder retired (hardwired neutral) while retaining and documenting the legacy Haze density modulation",
            )

            mote_structure = code.find("uniform int EFX_Dust_Mote_StructureHeader")
            mote_strength = code.find("uniform float EFX_Dust_Mote_Strength <")
            mote_max_distance = code.find("uniform float EFX_Dust_Mote_MaxDistance")
            mote_animation = code.find("uniform int EFX_Dust_Mote_AnimationHeader")
            mote_float = code.find("uniform float EFX_Dust_Mote_FloatStrength <")
            mote_wander = code.find("uniform float EFX_Dust_Mote_Wander <")
            mote_wander_speed = code.find("uniform float EFX_Dust_Mote_WanderSpeed")
            check(
                "EFX_Dust_Mote_SpatialHeader" not in code
                and "EFX_Dust_Mote_CameraResponse" not in code
                and "EFX_Dust_Haze_CameraResponse" not in code
                and min(mote_structure, mote_strength, mote_max_distance,
                        mote_animation, mote_float, mote_wander, mote_wander_speed) >= 0
                and mote_structure < mote_strength < mote_max_distance
                and mote_animation < mote_float < mote_wander < mote_wander_speed
                and 0 <= code.find("uniform float EFX_Dust_CameraResponse") < mote_structure,
                "Dust Mote Structure must lead with Strength, Density and Max Distance (the per-element Camera Movement Response controls are consolidated into the shared Volumetric Dust : Camera Projection control that precedes the element groups), and 3D Wander and Wander Speed must follow Float Strength in Atmospheric Motion, with no empty Spatial Response subgroup"),

        implementation_tooltips = {
            "DepthOfField": "EFX_DOF_Implementation",
            "VolumetricFog": "EFX_Fog_Implementation",
            "VolumetricDust": "EFX_Dust_Implementation",
        }
        implementation_uniform = implementation_tooltips.get(name)
        if implementation_uniform:
            implementation_declaration = uniforms.get(implementation_uniform)
            implementation_tooltip = (
                metadata_string(implementation_declaration[0], "ui_tooltip")
                if implementation_declaration else ""
            )
            implementation_lines = implementation_tooltip.splitlines()
            check(
                bool(implementation_tooltip.strip())
                and "*****" not in implementation_tooltip
                and 1 <= len(implementation_lines) <= 5
                and all(len(line) <= 68 for line in implementation_lines),
                f"{name}: Implementation tooltip must be concise, readable and free of banner text",
            )

        for uniform, (metadata, default) in uniforms.items():
            label = re.search(r'\bui_label\s*=\s*"([^"]*)"', metadata)
            if label and label.group(1).strip() == "Implementation":
                try:
                    index = int(default, 0)
                except ValueError:
                    index = -1
                check(index == 0,
                      f"{name}: {uniform} should default to its first implementation")

        quality_control = uniforms.get(spec["prefix"] + "Quality")
        check(
            quality_control is not None
            and selector_items(quality_control[0]) == QUALITY
            and "EFX_Kernel_Quality(" in code,
            f"{name}: Quality must expose Performance/Balanced/Quality/Ultra/Global and use the shared resolver",
        )
        check(profiles_are_monotonic(spec["profiles"]),
              f"{name}: quality workload must be monotonic from Performance to Ultra")

        # Verify that shader work expressions implement the advertised quality
        # profiles. This catches drift between UI/policy metadata and actual
        # tap, sample, ray or march-step counts.
        quality_source_contracts = {
            "DepthOfField": [
                r"const int ringCount = \(quality >= 3\) \? 5\s*:\s*\(quality >= 2\) \? 3\s*:\s*\(quality >= 1\) \? 2 : 1;",
                r"const int ringCount = quality \+ 1;",
                r"int ringCount = quality \+ 1;",
                r"float radius = EFX_DOF_MaxRadius \* centerCoC \* max\(EFX_DOF_Aperture, 0\.0\)\s*\* \(\(nearLayer \|\| fillOnly\) \? saturate\(EFX_DOF_NearBlur\) : saturate\(EFX_DOF_FarBlur\)\);",
            ],
            "AdaptiveLens": [
                r"if \(quality >= 1\)[\s\S]*?count = 5\.0;",
                r"if \(quality >= 2\)[\s\S]*?count = 9\.0;",
                r"if \(quality >= 3\)[\s\S]*?count = 13\.0;",
                r"const int shaftTaps = EFX_LightShaft_QualityTapCount\(qualityLadder\);",
            ],
            "VolumetricFog": [
                r"int requestedCount = \(quality == 0\) \? 4 : \(\(quality == 1\) \? 8 : \(\(quality == 2\) \? 12 : 16\)\);",
                r"const int requestedRays = \(quality <= 0\) \? 2 : \(\(quality == 1\) \? 2 : \(\(quality == 2\) \? 3 : 4\)\);",
                r"const int requestedSteps = \(quality <= 0\) \? 3 : \(\(quality == 1\) \? 4 : \(\(quality == 2\) \? 6 : 8\)\);",
            ],
            "VolumetricDust": [
                r"int requestedSteps = \(quality == 0\) \? 8 : \(quality == 1 \? 12 : \(quality == 2 \? 16 : 20\)\);",
                r"const int requestedRaysPT = \(quality <= 0\) \? 2 : \(\(quality == 1\) \? 2 : \(\(quality == 2\) \? 3 : 4\)\);",
                r"const int requestedStepsPT = \(quality <= 0\) \? 3 : \(\(quality == 1\) \? 4 : \(\(quality == 2\) \? 6 : 8\)\);",
            ],
        }
        for expression in quality_source_contracts[name]:
            check(
                re.search(expression, code, re.S) is not None,
                f"{name}: shader work ladder no longer matches its advertised Performance/Balanced/Quality/Ultra profile",
            )

        if name == "AdaptiveLens":
            check(
                "const float t = pow(max(u, 0.0), 1.4);" in code
                and "pow(max(t, 0.0), tailExponent)" in code,
                "Adaptive Lens anamorphic kernel must prove non-negative bases for fractional pow operations",
            )
            source_start = code.find("void EFX_AL_AnamSourcePS(")
            source_body = braced_body(code, source_start) if source_start >= 0 else ""
            daytime_start = code.find("if (EFX_AL_AnamorphicDaytimeBypass)")
            daytime_body = braced_body(code, daytime_start) if daytime_start >= 0 else ""
            common_path = base / "Core" / "EchelonFX_Common.fxh"
            try:
                common_code = strip_comments(common_path.read_text(encoding="utf-8"))
                sample_start = common_code.find("float4 EFX_SampleColor(float2 uv)")
                sample_body = braced_body(common_code, sample_start) if sample_start >= 0 else ""
            except OSError as exc:
                check(False, f"Adaptive Lens shared color-sampling helper unavailable: {exc}")
                sample_body = ""
            check(
                renderer_specialized_branch(code, "EFX_AL_AnamorphicDaytimeBypass")
                and bool(daytime_body)
                and "[unroll] for (int s = 0; s < 5; s++)" in daytime_body
                and daytime_body.count("EFX_SampleColor(") == 1
                and "tex2Dlod(ReShade::BackBuffer" in sample_body
                and "tex2D(" not in sample_body,
                "Adaptive Lens daytime bypass must skip its five fixed-screen color samples on modern targets while retaining D3D9 flattening and explicit-LOD sampling",
            )
            source_guard_start = source_body.find("[branch] if (sourceRadiusPx > 0.0)")
            source_guard_body = (
                braced_body(source_body, source_guard_start)
                if source_guard_start >= 0 else ""
            )
            source_loop = source_guard_body.find("[unroll]") if source_guard_body else -1
            check(
                bool(source_guard_body)
                and source_loop >= 0
                and "for (int i = 0; i < 8; ++i)" in source_guard_body[source_loop:]
                and "acc += EFX_AL_AnSourceGate(texcoord + offsetPixels * ReShade::PixelSize) * daytimeAtten;" in source_guard_body
                and "acc += (sourceRadiusPx > 0.0)" not in source_body,
                "Adaptive Lens zero-radius source dilation must skip the complete 8-tap gather while preserving the nonzero tap path",
            )
            streak_start = code.find("void EFX_AL_AnamStreakPS(")
            streak_body = braced_body(code, streak_start) if streak_start >= 0 else ""
            check(
                bool(streak_body)
                and "for (int b = 0; b < blades; ++b)" in streak_body
                and "if (b < blades)" not in streak_body,
                "Adaptive Lens blade loop must not carry a redundant in-range branch",
            )
            displacement_pattern = re.compile(
                r"#if\s+EFX_API_D3D9\s*"
                r"\[flatten\]\s*#else\s*\[branch\]\s*#endif\s*"
                r"if\s*\(anamCADisplaced\)"
            )
            displacement_sites = list(displacement_pattern.finditer(streak_body))
            displacement_bodies = [
                braced_body(streak_body, match.start()) for match in displacement_sites
            ]
            check(
                len(displacement_sites) == 2
                and all(body and "tex2Dlod(" in body
                        and re.search(r"\btex2D\s*\(", body) is None
                        for body in displacement_bodies)
                and "const bool anamCADisplaced = anamCAActive && anamCAOffsetUV > 0.0;" in streak_body
                and "const int anamCAMode = EFX_AL_OverrideCA ? EFX_AL_CA : 0;" in streak_body,
                "Adaptive Lens uniform chromatic displacement must branch before shifted samples while retaining the D3D9 flattened path",
            )
            stale_comment_fragments = (
                "re-added the 4 axis neighbors",
                "double-counting them",
                "underweighting isolated bright",
            )
            check(
                not any(fragment in source for fragment in stale_comment_fragments)
                and "(Performance\n\n" not in source,
                "Adaptive Lens comments must not retain obsolete or incomplete source-mask fix notes",
            )

        if name == "VolumetricFog":
            fog_uniform_branch_conditions = (
                "motionConsumerActive && EFX_Motion_Published(EFX_Fog_FrameCount)",
                "EFX_Fog_WindEnable && EFX_Fog_WindStrength > 0.0",
                "(EFX_Fog_WindBehavior == 1 || EFX_Fog_WindBehavior == 3) && EFX_Fog_WindTurbulence > 0.0",
                "(EFX_Fog_WindBehavior == 2 || EFX_Fog_WindBehavior == 3) && EFX_Fog_WindGusts > 0.0",
                "EFX_Fog_BoundaryIrregularity",
            )
            check(
                all(renderer_specialized_branch(code, condition)
                    for condition in fog_uniform_branch_conditions),
                "Volumetric Fog must use coherent modern branches to bypass unused motion, wind, turbulence, gust and boundary-noise work while retaining D3D9 flattening",
            )
            fog_density_pos = code.find("float density = max(EFX_Fog_Density, 0.0);")
            fog_humidity_pos = code.find("const float fogHumidity = saturate(EFX_Fog_Humidity);")
            fog_bypass_pos = code.find(
                "const bool fogConfigured = strength > 0.0 && (density > 0.0 || EFX_Fog_Humidity > 0.0);"
            )
            fog_humidity_apply_pos = code.find("density = density + 0.10 * fogHumidity;")
            fog_coarse_start = code.find("bool EFX_Fog_CoarsePathAllowed()")
            fog_coarse_body = braced_body(code, fog_coarse_start) if fog_coarse_start >= 0 else ""
            fog_half_start = code.find("void EFX_Fog_EstimateHalfPS(")
            fog_quarter_start = code.find("void EFX_Fog_EstimateQuarterPS(")
            fog_half_body = braced_body(code, fog_half_start) if fog_half_start >= 0 else ""
            fog_quarter_body = braced_body(code, fog_quarter_start) if fog_quarter_start >= 0 else ""
            fog_wrapper_start = code.find("float4 EFX_Fog_CompositeBody(")
            fog_wrapper_body = braced_body(code, fog_wrapper_start) if fog_wrapper_start >= 0 else ""
            check(
                bool(fog_half_body) and bool(fog_quarter_body)
                and fog_half_body.find("EFX_Fog_ResolvedResolution()")
                    < fog_half_body.find("EFX_Fog_CoarsePathAllowed()")
                and fog_half_body.find("return;") < fog_half_body.find("EFX_Fog_CoarsePathAllowed()")
                and fog_quarter_body.find("EFX_Fog_ResolvedResolution()")
                    < fog_quarter_body.find("EFX_Fog_CoarsePathAllowed()")
                and fog_quarter_body.find("return;") < fog_quarter_body.find("EFX_Fog_CoarsePathAllowed()")
                and bool(fog_wrapper_body)
                and fog_wrapper_body.find("EFX_Fog_ResolvedResolution()")
                    < fog_wrapper_body.find("EFX_Fog_CoarsePathAllowed()"),
                "Volumetric Fog inactive resolution passes and Full-resolution receiver must resolve the tier before checking coarse eligibility",
            )
            check(
                fog_density_pos >= 0
                and fog_density_pos < fog_bypass_pos < fog_humidity_pos < fog_humidity_apply_pos
                and "const bool bypass = !depthState.usable || !fogConfigured;" in code[fog_bypass_pos:fog_bypass_pos + 160]
                and "[branch] if (!bypass)" in code
                and bool(fog_coarse_body)
                and "const bool localGrainActive = EFX_Fog_OverrideGrain" in fog_coarse_body
                and "EFX_Fog_Grain > 0 && EFX_Fog_GrainAmount > 0.0" in fog_coarse_body
                and "const bool localDDActive = EFX_Fog_OverrideDD" in fog_coarse_body
                and "EFX_Fog_DebandMode > 0 && EFX_Fog_DebandStrength > 0.0" in fog_coarse_body
                and "EFX_Fog_DitherMode > 0 && EFX_Fog_DitherStrength > 0.0" in fog_coarse_body
                and "&& !EFX_Fog_OverrideGrain && !EFX_Fog_OverrideDD" not in fog_coarse_body
                and "EFX_Fog_Density > 0.0" in fog_coarse_body
                and "EFX_Fog_Humidity > 0.0" in fog_coarse_body,
                "Volumetric Fog must preserve the Humidity baseline floor at zero base density in full- and reduced-resolution paths",
            )
            height_uniform = uniforms.get("EFX_Fog_FogHeight")
            fog_height_pos = code.find("uniform float EFX_Fog_FogHeight")
            fog_curve_pos = code.find("uniform float EFX_Fog_FogCurve")
            fog_height_mask_pos = code.find("fogAmount *= fogHeightMask * fogHeightFalloffMask;")
            scene_adapt_pos = code.find("fogAmount = saturate(fogAmount * EFX_VCore_SceneLumaAdapt")
            ray_trace_pos = code.find("float3 ptLight =")
            check(
                height_uniform is not None
                and metadata_string(height_uniform[0], "ui_label") == "Fog Height"
                and height_uniform[1] == "0.0"
                and metadata_number(height_uniform[0], "ui_min") == 0.0
                and metadata_number(height_uniform[0], "ui_max") == 1.0
                and fog_height_pos >= 0 and fog_curve_pos > fog_height_pos,
                "Volumetric Fog must expose a neutral-default Fog Height slider immediately above Fog Curve",
            )
            check(
                "fogHeightMask = 1.0" in code
                and "if (fogHeight > 0.0)" in code
                and "fogHeight * (1.0 + fogHeightBoundaryOffset)" in code
                and "fogHeightMask = smoothstep(0.0, fadeEnd, saturate(uv.y));" in code
                and "fogHeightFalloffMask = 1.0" in code
                and "fogAmount *= fogHeightMask * fogHeightFalloffMask;" in code
                and scene_adapt_pos >= 0 and fog_height_mask_pos > scene_adapt_pos
                and ray_trace_pos > fog_height_mask_pos,
                "Fog Height must fade from clear at the top to full fog below its boundary, preserving the zero default",
            )
            check(
                "fogHeightBoundaryOffset += ((edgeA + edgeB) * 0.5 - 0.5)" in code
                and "fogHeightBoundaryOffset += ((boundaryNoise + boundaryNoise2) * 0.5 - 0.5)" in code
                and "fogHeightBoundaryOffset" in code,
                "Fog Height fade edge must participate in atmospheric motion and Organic Boundaries noise",
            )
            position_space_start = code.find("const int positionSpace =")
            fog_amount_start = code.find("float fogAmount = 0.0;", position_space_start)
            check(
                position_space_start >= 0 and fog_amount_start > position_space_start
                and "EFX_Fog_FogHeight" not in code[position_space_start:fog_amount_start]
                and "fogHeight" not in code[position_space_start:fog_amount_start],
                "Fog Height must not participate in camera projection or positioning-space reconstruction",
            )
            check(
                "fogScatteringActive && fogHeightMask > EFX_EPSILON" in code
                and "saturate(uv.y)" in code,
                "Fog Height must skip Scattered Fog gathering where opacity is fully faded",
            )

            # The reduced estimator call graph must not sample its own Half/
            # Quarter MRTs. Reconstruction belongs exclusively to the
            # full-resolution receiver wrapper.
            fog_core_start = code.find("float4 EFX_Fog_CompositeCore(")
            fog_core = braced_body(code, fog_core_start) if fog_core_start >= 0 else ""
            fog_wrapper_start = code.find("float4 EFX_Fog_CompositeBody(")
            fog_wrapper = braced_body(code, fog_wrapper_start) if fog_wrapper_start >= 0 else ""
            check(
                bool(fog_core)
                and "EFX_BilateralUpsampleRGBA(" not in fog_core
                and "EFX_Fog_HalfLayerPoint" not in fog_core
                and "EFX_Fog_QuarterLayerPoint" not in fog_core
                and "EFX_Fog_HalfDepthGuidePoint" not in fog_core
                and "EFX_Fog_QuarterDepthGuidePoint" not in fog_core,
                "Volumetric Fog estimator core must not sample its own Half/Quarter MRTs",
            )
            check(
                bool(fog_wrapper)
                and "EFX_BilateralUpsampleRGBA(" in fog_wrapper
                and "coarseLayer.a >= 0.0" in fog_wrapper
                and "EFX_Kernel_DepthGateD(receiverDepth, depthState, 1.0)" in fog_wrapper
                and (("return EFX_Fog_CompositeCore(" in fog_wrapper)
                     or ("if (!coarseResultReady)" in fog_wrapper
                         and "result = EFX_Fog_CompositeCore(" in fog_wrapper
                         and "return result;" in fog_wrapper))
                and "EFX_Fog_CompositeCore(samplePos, sampleUV, source, true, guideOut.r, physicalLayer, ignoredFogDepth, ignoredMotion)" in code,
                "Volumetric Fog must reconstruct only in the full-resolution wrapper and retain unsupported-footprint fallback",
            )
            fog_motion_start = code.find(
                "if (motionConsumerActive && EFX_Motion_Published(EFX_Fog_FrameCount))"
            )
            fog_motion_body = braced_body(code, fog_motion_start) if fog_motion_start >= 0 else ""
            fog_usrr_start = code.find("void EFX_Fog_USRRResolvePS(")
            fog_usrr_body = braced_body(code, fog_usrr_start) if fog_usrr_start >= 0 else ""
            check(
                bool(fog_motion_body)
                and "const bool motionConsumerActive = (cameraResponse > 0.0 && spatialFieldActive" in code
                  and "|| historyChainActive;" in code
                  and "const float motionConfidenceThreshold = EFX_Fog_OverrideMotion ? EFX_Fog_MotionConfidence : -1.0;" in code
                  and "EFX_Motion_Confidence(motionSample) >= motionConfidenceThreshold" in code
                and renderer_specialized_branch(
                    code,
                    "motionConsumerActive && EFX_Motion_Published(EFX_Fog_FrameCount)",
                )
                and fog_motion_body.find("EFX_Motion_Published") <= fog_motion_body.find("EFX_Motion_Sample(uv)")
                and bool(fog_usrr_body)
                and "settings0.y > 0.0 && EFX_Fog_CameraResponse > 0.0" in fog_usrr_body
                and fog_usrr_body.find("settings0.y > 0.0 && EFX_Fog_CameraResponse > 0.0")
                    < fog_usrr_body.find("motionPublished = EFX_Motion_Published")
                    < fog_usrr_body.find("EFX_Motion_Sample(uv)")
                and fog_usrr_body.find("motionPublished = EFX_Motion_Published")
                    < fog_usrr_body.find("[branch] if (motionPublished)")
                    < fog_usrr_body.find("EFX_Motion_Sample(uv)"),
                "Volumetric Fog must bypass temporal reservoir motion reads at response zero and validate publication before sampling",
            )
            fog_response = uniforms.get("EFX_Fog_CameraResponse")
            check(
                fog_response is not None
                and "EFX_Fog_DepthAwareRefinement" not in code
                and "const float cameraResponse = saturate(EFX_Fog_CameraResponse);" in code
                and "cameraResponse > 0.0 && spatialFieldActive" in code
                and "EFX_Spatial_HybridMouseOffsetPerDepthRefined(" in code
                and re.search(r"EFX_Spatial_HybridMouseOffsetPerDepthRefined\(\s*tanV,\s*tanH,\s*cameraResponse", code) is not None
                and "EFX_Spatial_MotionAnchorOffsetWeighted(" in code
                and "EFX_Spatial_ScreenCameraOffsetUV(" in code
                and "Motion-Weighted" in code and "Receiver-Tangent" in code,
                "Volumetric Fog must fold normal refinement into Camera Movement Response and implement all four positioning spaces",
            )

        if name == "VolumetricDust":
            dust_motion_start = code.find(
                "if (motionConsumerActive && EFX_Motion_Published(EFX_Dust_FrameCount))"
            )
            dust_motion_body = braced_body(code, dust_motion_start) if dust_motion_start >= 0 else ""
            dust_usrr_start = code.find("void EFX_Dust_USRRResolvePS(")
            dust_usrr_body = braced_body(code, dust_usrr_start) if dust_usrr_start >= 0 else ""
            check(
                renderer_specialized_branch(
                    code, "moteStrength > 0.0 && moteDensity > 0.0"
                )
                and renderer_specialized_branch(code, "moteStrength > 0.0"),
                "Volumetric Dust must skip uniform mote wind and phase-response work when motes are inactive while preserving D3D9 flattening",
            )
            check(
                bool(dust_motion_body)
                and "const bool motionConsumerActive = (maxCameraResponse > 0.0" in code
                and "const bool motionFadeActive = moteEvalEnabled && EFX_Dust_Mote_MotionFade > 0.0" in code
                  and "&& moteCameraResponse > 0.0;" in code
                  and "|| motionFadeActive || movementSpawnActive" in code
                  and "const float motionConfidenceThreshold = EFX_Dust_OverrideMotion ? EFX_Dust_MotionConfidence : -1.0;" in code
                  and "EFX_Motion_Confidence(motionSample) >= motionConfidenceThreshold" in code
                and renderer_specialized_branch(
                    code,
                    "motionConsumerActive && EFX_Motion_Published(EFX_Dust_FrameCount)",
                )
                and dust_motion_body.find("EFX_Motion_Published") <= dust_motion_body.find("EFX_Motion_Sample(uv)")
                and bool(dust_usrr_body)
                and "settings0.y > 0.0 && maxCameraResponse > 0.0" in dust_usrr_body
                and dust_usrr_body.find("settings0.y > 0.0 && maxCameraResponse > 0.0")
                    < dust_usrr_body.find("motionPublished = EFX_Motion_Published")
                    < dust_usrr_body.find("EFX_Motion_Sample(uv)")
                and dust_usrr_body.find("motionPublished = EFX_Motion_Published")
                    < dust_usrr_body.find("[branch] if (motionPublished)")
                    < dust_usrr_body.find("EFX_Motion_Sample(uv)"),
                "Volumetric Dust must bypass temporal reservoir motion reads when both active element responses are zero (the consolidated response, the mote Movement Fade / Movement Spawn and the contribution history gate the shared flow fetch, and the consumer-side Confidence Threshold applies only while Override Motion Vectors is enabled)",
            )
            sprite_mask_pos = code.find("moteD *= spriteCoverage;")
            sprite_coverage_start = code.find("float spriteCoverage = saturate(moteSpriteSample.a);")
            mote_contribution_pos = code.find("const float moteContribution =")
            mote_density_start = code.find("float EFX_Dust_MoteDensity(")
            mote_density_body = braced_body(code, mote_density_start) if mote_density_start >= 0 else ""
            sprite_uv_gate_pos = mote_density_body.find("if (EFX_Dust_Mote_UseSpriteTexture)")
            sprite_uv_gate = braced_body(mote_density_body, sprite_uv_gate_pos) if sprite_uv_gate_pos >= 0 else ""
            check(
                sprite_mask_pos >= 0 and sprite_coverage_start >= 0
                and sprite_mask_pos > sprite_coverage_start
                and mote_contribution_pos > sprite_mask_pos
                and "moteSpriteSample.rgb" in code
                and "moteAtlasInset = 1.0 / 128.0" in sprite_uv_gate
                and "spriteSeed = frac(" in sprite_uv_gate
                and mote_density_body.count("spriteSeed = frac(") == 1,
                "Volumetric Dust must preserve the optional atlas alpha/RGB path while gating all per-mote UV/hash work behind its uniform switch",
            )
            check(
                "length(scaledDelta)" in code
                and "delta.z / max(moteRadius * shapeAxis.z" in code
                and "shapeClass" in code
                and "EFX_DUST_MOTE_SHAPE_VARIATION" in code,
                "Volumetric Dust motes must use varied finite 3D particle shapes rather than flat repeated discs",
            )
            check(
                "moteCoverageSteps" in code
                and "int(ceil(marchDistance / max(targetMoteStep, 1.0e-4))), 48" in code
                and "stepCount = max(requestedSteps, moteCoverageSteps)" in code
                and "at most 48 steps" in source
                and "const float moteCellScale = marchDistance / max(maxDistance, EFX_EPSILON);" in code
                and "moteBaseSize * smallestDepthScale * moteCellScale" in code
                and "const float effectiveMoteSize = moteBaseSize * moteSizeFade * moteCellScale;" in code
                and "moteD = EFX_Dust_MoteDensity(motePos + moteSpawnOffset, effectiveMoteSize" in code
                and "moteAdvect = moteWindOffset * EFX_DUST_MOTE_FIELD_ADVECTION_SCALE" in code
                and "const float moteRadianceStepWeight = (stepLen / max(marchDistance, EFX_EPSILON)) * 12.0;" in code,
                "Volumetric Dust must adapt shared march coverage to the scaled mote lattice (the near-camera cell scale keeps foreground marches populated; the mote radiance weight is march-normalized so each particle scatters a fixed amount) with a documented bounded 48-step cap",
            )
            check(selector_items(uniforms["EFX_Dust_Resolution"][0]) == ["Full", "Half", "Quarter", "Global"]
                  and "EFX_Dust_EstimateHalfPS" in code
                  and "EFX_Dust_EstimateQuarterPS" in code,
                  "Volumetric Dust must expose the shared resolution choices and both coarse Haze estimators")
            check("hazeOnlyEstimate" in code
                  and "hazeColor * hazeRadiance * hazeVisibility" in code
                  and "useReducedHaze = coarseHazeLayer.a >= 0.0;" in code,
                  "Volumetric Dust reduced resolution must isolate final tinted haze radiance/transmittance and retain fallback")
            dust_core_start = code.find("float4 EFX_Dust_CompositeCore(")
            dust_core = braced_body(code, dust_core_start) if dust_core_start >= 0 else ""
            dust_layer_start = code.find("float4 EFX_Dust_USRRLayerPS(")
            dust_layer = braced_body(code, dust_layer_start) if dust_layer_start >= 0 else ""
            check(
                bool(dust_core)
                and "EFX_BilateralUpsampleRGBA(" not in dust_core
                and "EFX_Dust_HalfHazeLayerPoint" not in dust_core
                and "EFX_Dust_QuarterHazeLayerPoint" not in dust_core
                and "EFX_Dust_HalfDepthGuidePoint" not in dust_core
                and "EFX_Dust_QuarterDepthGuidePoint" not in dust_core,
                "Volumetric Dust estimator core must not sample its own Half/Quarter MRTs",
            )
            check(
                bool(dust_layer)
                and "EFX_BilateralUpsampleRGBA(" in dust_layer
                and "useReducedHaze = coarseHazeLayer.a >= 0.0;" in dust_layer
                and "EFX_Dust_CompositeCore(" in dust_layer,
                "Volumetric Dust full-resolution layer must own coarse reconstruction and the fallback decision",
            )
            check("EFX_Dust_MoteDensity(motePos + moteSpawnOffset, effectiveMoteSize" in code
                  and "moteSpriteSample.a" in code
                  and "EFX_Dust_MoteNormalSampler" in code
                  and "EFX_DUST_SPRITE_MEAN_COVERAGE, unresolvedSprite" in code
                  and "EFX_Dust_RTImplementation" in code,
                  "Volumetric Dust must retain full-resolution mote density/sprite coverage and path-traced lighting")
            mote_density_start = code.find("float EFX_Dust_MoteDensity(")
            mote_density_body = (
                braced_body(code, mote_density_start)
                if mote_density_start >= 0 else ""
            )
            check(
                bool(mote_density_body)
                and "const float sizeSample = shapeHash.z;" in mote_density_body
                and "toneMappedLuma" not in mote_density_body
                and "lumaC" not in mote_density_body
                and "sceneLumaAdapt" not in mote_density_body
                and "toneMappedLuma" not in mote_density_body
                and "effectiveThreshold = lerp" not in code
                and "moteD *= sceneLumaAdapt" not in code
                and "moteBrightGate" not in code
                and "spriteSeed = frac(" in mote_density_body
                and "Particle placement is independent of local screen brightness by" in source
                and "opt-in Light-Weighted Spawn is the only path" in source
                and uniforms.get("EFX_Dust_Mote_LightWeightedSpawn", ("", "1"))[1] == "0.0"
                and "const float moteSpawnBias = lightSpawnBase * (1.0 - 0.5 * depthRatio);" in code
                and "* (moteSpawnGate - 0.35) * 0.4;" in code,
                "Volumetric Dust particle occupancy and geometry must remain volume-stable and independent of local screen luminance by default, with the opt-in Light-Weighted Spawn as the only light-driven occupancy bias (through the dedicated spawn-bias parameter)",
            )
            core_path = base / "Core" / "EchelonFX_VolumetricDustCore.fxh"
            try:
                dust_core_source = core_path.read_text(encoding="utf-8")
                dust_core_code = strip_comments(dust_core_source)
            except OSError as exc:
                check(False, f"Volumetric Dust lifecycle core unavailable: {exc}")
                dust_core_code = ""
            wind_start = dust_core_code.find("void EFX_VCore_ComputeWind(")
            wind_body = braced_body(dust_core_code, wind_start) if wind_start >= 0 else ""
            mote_float_start = dust_core_code.find("void EFX_VCore_MoteFloatMotion(")
            mote_float_body = (
                braced_body(dust_core_code, mote_float_start)
                if mote_float_start >= 0 else ""
            )
            check(
                bool(wind_body)
                and all(renderer_specialized_branch(wind_body, condition) for condition in (
                    "windEnable && windStrength > 0.0",
                    "(windBehavior == 1 || windBehavior == 3) && windTurbulence > 0.0",
                    "(windBehavior == 2 || windBehavior == 3) && windGusts > 0.0",
                ))
                and bool(mote_float_body)
                and renderer_specialized_branch(
                    mote_float_body, "floatStrength > 0.0 && floatSpeed > 0.0"
                )
                and re.search(r"\btex2D(?:lod|grad)?\s*\(", wind_body) is None
                and re.search(r"\btex2D(?:lod|grad)?\s*\(", mote_float_body) is None,
                "Volumetric Dust wind and float helpers must branch only on uniform controls and keep their procedural paths texture-free",
            )
            lifecycle_start = dust_core_code.find("float EFX_VCore_MoteLifecycleOpacity(")
            lifecycle_body = (
                braced_body(dust_core_code, lifecycle_start)
                if lifecycle_start >= 0 else ""
            )
            check(
                "aliveWindow <= EFX_EPSILON || age >= aliveWindow" in lifecycle_body
                and "fade = min(max(fadeDuration, 0.01), aliveWindow * 0.5)" in lifecycle_body
                and "smoothstep(0.0, fade, age)" in lifecycle_body
                and "smoothstep(0.0, fade, aliveWindow - age)" in lifecycle_body,
                "Volumetric Dust lifecycle must smoothly fade in/out and clamp fades to the live window",
            )
            check(
                uniforms.get("EFX_Dust_Mote_UseSpriteTexture", ("", "true"))[1].lower() == "false"
                and uniforms.get("EFX_Dust_Mote_Scattering", ("", "0"))[1] == "0.75"
                and uniforms.get("EFX_Dust_Mote_Visibility", ("", "0"))[1] == "1.0"
                and uniforms.get("EFX_Dust_Mote_LightEmission", ("", "0"))[1] == "0.0"
                and uniforms.get("EFX_Dust_Mote_MotionFade", ("", "1"))[1] == "0.0"
                and uniforms.get("EFX_Dust_Mote_MovementSpawn", ("", "1"))[1] == "0.0"
                and uniforms.get("EFX_Dust_Mote_SpriteRelief", ("", "1"))[1] == "0.0"
                and uniforms.get("EFX_Dust_Haze_LightShaftStructure", ("", "1"))[1] == "0.0"
                and uniforms.get("EFX_Dust_Haze_DistanceAttenuation", ("", "1"))[1] == "0.0"
                and "const float moteLumaAdapt = lerp(1.0, sceneLumaAdapt * sceneLumaAdapt," in code
                and "moteD *= moteMotionFade;" in code
                and "length(EFX_CameraProjection_MouseDelta)" in code
                and "saturate(EFX_Dust_Mote_MotionFade) * moteCameraResponse" in code,
                "Volumetric Dust defaults must render solid lit 3D particles that react to scene light (no default self-emission; the squared luminance adaptation, the Movement Fade scaled by the shared Camera Movement Response, Movement Spawn, Sprite Relief, Light-Shaft Structure and Distance Attenuation stay opt-in); sprite-atlas masking stays optional and off by default",
            )
            check(
                "EFX_Dust_MotePhaseResponse" in code
                and "dualLobePhase" in code
                and "clamp(dualLobePhase * 0.25, 0.25, 3.0)" in code
                and "HGPhase(cosTheta, -0.35 * g)" in code
                and "world-space light direction" in code,
                "Volumetric Dust mote lighting must document and use the bounded dual-lobe phase approximation",
            )
            optional_controls = {
                "EFX_Dust_Haze_PlumeStrength": ("Dust Haze", "Plume Strength"),
                "EFX_Dust_Haze_SmokeBillows": ("Dust Haze", "Smoke Billows"),
                "EFX_Dust_Mote_OrganicClumping": ("Dust Mote", "Organic Clumping"),
                "EFX_Dust_Mote_ParticleSoftness": ("Dust Mote", "Particle Softness"),
            }
            for control_name, (category, label) in optional_controls.items():
                declaration = uniforms.get(control_name)
                check(
                    declaration is not None
                    and metadata_string(declaration[0], "ui_category") == category
                    and metadata_string(declaration[0], "ui_label") == label
                    and metadata_number(declaration[0], "ui_min") == 0.0
                    and metadata_number(declaration[0], "ui_max") == 1.0
                    and metadata_number(declaration[0], "ui_step") == 0.01
                    and declaration[1] == "0.0",
                    f"Volumetric Dust {control_name} must be a 0-default opt-in Structure control",
                )
            haze_density_start = code.find("float EFX_Dust_HazeDensity(")
            haze_density_body = braced_body(code, haze_density_start) if haze_density_start >= 0 else ""
            mote_density_start = code.find("float EFX_Dust_MoteDensity(")
            mote_density_body = braced_body(code, mote_density_start) if mote_density_start >= 0 else ""
            haze_optional_branch_conditions = (
                "EFX_Dust_Haze_PlumeStrength > 0.0",
                "EFX_Dust_Haze_SmokeBillows > 0.0",
            )
            mote_optional_branch_conditions = (
                "EFX_Dust_Mote_OrganicClumping > 0.0",
                "EFX_Dust_Mote_LifecycleEnable",
                "EFX_Dust_Mote_Wander > 0.0",
            )
            check(
                bool(haze_density_body) and bool(mote_density_body)
                and all(renderer_specialized_branch(haze_density_body, condition)
                        for condition in haze_optional_branch_conditions)
                and all(renderer_specialized_branch(mote_density_body, condition)
                        for condition in mote_optional_branch_conditions)
                and "const float safeMoteSize = max(moteSize, 0.1);" in mote_density_body
                and "const float wanderAmp = max(EFX_Dust_Mote_Wander, 0.0) * safeMoteSize * 0.5;" in mote_density_body,
                "Volumetric Dust must branch around optional plume/billow/clumping/lifecycle/wander work inside their owning functions and preserve the positive mote-size invariant",
            )
            check(
                "float3 shapeAxis =" in mote_density_body
                and "const float3 shapeAxis =" not in mote_density_body
                and "shapeAxis.x *=" in mote_density_body,
                "Volumetric Dust mote shape axis must be mutable because its X component receives bounded per-cell variation",
            )
            check(
                "const float classGe1 = step(0.5, shapeClass);" in mote_density_body
                and "const float classGe2 = step(1.5, shapeClass);" in mote_density_body
                and "const float classGe3 = step(2.5, shapeClass);" in mote_density_body
                and not re.search(r"\belse\s+if\s*\(shapeClass", mote_density_body),
                "Volumetric Dust varying particle-shape classes must use branchless one-hot selection",
            )
            check(
                "if (EFX_Dust_Haze_PlumeStrength > 0.0)" in haze_density_body
                and "EFX_VCore_DomainWarp(" in haze_density_body
                and "plumeDomain" in haze_density_body
                and "if (EFX_Dust_Haze_SmokeBillows > 0.0)" in haze_density_body
                and "billowDomain" in haze_density_body
                and "EFX_VCore_FBM(billowDomain)" in haze_density_body,
                "Volumetric Dust plume and smoke-billow density must be independent optional warped-3D fields",
            )
            check(
                "if (EFX_Dust_Mote_OrganicClumping > 0.0)" in mote_density_body
                and "effectiveThreshold = saturate(EFX_Dust_Mote_Threshold) + spawnBias;" in mote_density_body
                and "particleSoftness > 0.0" in mote_density_body
                and ": falloff * falloff" in mote_density_body
                and "const float softenedEdge = 1.0;" in mote_density_body
                and "const float falloffStart = lerp(0.58, 0.42, particleSoftness);" in mote_density_body
                and re.search(r"smoothstep\(\s*0\.08,\s*0\.92,\s*spriteCoverage\)", code) is not None
                and "const float cellHashX = EFX_VCore_Hash31(" in mote_density_body
                and "[flatten] if (cellHashX < effectiveThreshold)" in mote_density_body
                and mote_density_body.find("if (cellHashX < effectiveThreshold)")
                    < mote_density_body.find("const float3 cellHash =")
                and "organicRadiusBias" in mote_density_body,
                "Volumetric Dust clumping and particle softness must be explicitly gated and preserve the original zero-softness falloff",
            )
            dust_resolution_start = code.find("int EFX_Dust_ResolvedResolution()")
            dust_resolution_body = (
                braced_body(code, dust_resolution_start)
                if dust_resolution_start >= 0 else ""
            )
            check(
                bool(dust_resolution_body)
                and (("if (EFX_Dust_Resolution != EFX_KERNEL_RESOLUTION_GLOBAL)" in dust_resolution_body
                      and dust_resolution_body.find("return EFX_Kernel_Resolution(EFX_Dust_Resolution, false, 0);")
                          < dust_resolution_body.find("const float4 fw0 = EFX_Kernel_Texel(0);"))
                     or ("int result = EFX_Kernel_Resolution(EFX_Dust_Resolution, false, 0);" in dust_resolution_body
                         and "if (EFX_Dust_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL)" in dust_resolution_body
                         and "return result;" in dust_resolution_body
                         and dust_resolution_body.find("if (EFX_Dust_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL)")
                             < dust_resolution_body.find("const float4 fw0 = EFX_Kernel_Texel(0);")))
                and "EFX_Kernel_Texel(8)" in dust_resolution_body,
                "Volumetric Dust explicit Full/Half/Quarter resolution must resolve before any Framework control fetch",
            )
            half_estimate = braced_body(code, code.find("void EFX_Dust_EstimateHalfPS("))
            quarter_estimate = braced_body(code, code.find("void EFX_Dust_EstimateQuarterPS("))
            check(
                "EFX_Dust_ResolvedResolution() != EFX_KERNEL_RESOLUTION_HALF" in half_estimate
                and half_estimate.find("return;") < half_estimate.find("EFX_Dust_CoarseHazeAllowed()")
                and "EFX_Dust_ResolvedResolution() != EFX_KERNEL_RESOLUTION_QUARTER" in quarter_estimate
                and quarter_estimate.find("return;") < quarter_estimate.find("EFX_Dust_CoarseHazeAllowed()"),
                "Volumetric Dust unused Half/Quarter estimator targets must exit before per-pixel Framework/depth eligibility reads",
            )
            dust_owner_start = code.find("float4 EFX_Dust_USRRLayerPS(")
            dust_owner_body = braced_body(code, dust_owner_start) if dust_owner_start >= 0 else ""
            check(
                bool(dust_owner_body)
                and dust_owner_body.find("const int resolution = EFX_Dust_ResolvedResolution();")
                    < dust_owner_body.find("EFX_Dust_CoarseHazeAllowed()")
                and "resolution == EFX_KERNEL_RESOLUTION_HALF" in dust_owner_body
                and "resolution == EFX_KERNEL_RESOLUTION_QUARTER" in dust_owner_body,
                "Volumetric Dust Full/Global resolution must bypass coarse-haze eligibility and depth-state work",
            )
            dust_march_start = code.find("[loop] for (int i = 0; i < stepCount")
            dust_march_body = braced_body(code, dust_march_start) if dust_march_start >= 0 else ""
            check(
                bool(dust_march_body)
                and "[branch]\n            if (hazeConfiguredEnabled)" in dust_march_body
                and "[branch]\n                if (!useReducedHaze)" in dust_march_body
                and "[branch] if (moteEvalEnabled)" in dust_march_body
                and "hazeCameraResponse" in dust_march_body
                and "moteCameraResponse" in dust_march_body
                and "EFX_Spatial_ViewMouseOffset(" in dust_march_body
                and "EFX_Spatial_MotionAnchorOffsetWeighted(" in dust_march_body
                and "EFX_Spatial_ScreenCameraOffset(" in dust_march_body
                and "positionSpace == 3" in dust_march_body
                and dust_march_body.find("[branch] if (moteEvalEnabled)")
                    < dust_march_body.find("motePos = positionSpace == 3")
                and "moteNearSizeForBudget" in code
                and "moteFarSizeForBudget" in code
                and "moteNearSize, moteFarSize" in code
                and "moteBaseSize" in code,
                "Volumetric Dust must skip inactive-element ray-position reconstruction and hoist mote size controls outside the march",
            )
            check(
                "const float sharedCameraResponse = saturate(EFX_Dust_CameraResponse);" in code
                and "const float maxCameraResponse = max(hazeCameraResponse, moteCameraResponse);" in code
                and "if (maxCameraResponse > 0.0 && (positionSpace == 0 || positionSpace == 3))" in code
                and "EFX_Dust_DepthAwareRefinement" not in code
                and "EFX_Spatial_HybridMouseOffsetPerDepthRefined(" in code
                and code.count("EFX_Spatial_HybridMouseOffsetPerDepthRefined(") == 1
                and code.count("EFX_Spatial_HybridMarchPosition(") == 2
                and code.count("EFX_Spatial_ViewMouseOffset(") == 2
                and code.count("EFX_Spatial_MotionAnchorOffsetWeighted(") == 2
                and code.count("EFX_Spatial_ScreenCameraOffset(") == 2
                and "const bool motionConsumerActive = (maxCameraResponse > 0.0" in code,
                "Volumetric Dust must share one cursor/depth-normal fit and flow sample while both elements apply the consolidated Camera Movement Response in all four spaces",
            )

        if name == "VolumetricDust":
            stale_composite_comment_fragments = (
                "lerp weight applied the amount a second time",
                "the diagnostic view 6 (the amount) never matched what the composite applied",
            )
            check(
                not any(fragment in source for fragment in stale_composite_comment_fragments),
                "Volumetric Dust comments must describe the current extinction/radiance composite, not obsolete fix history",
            )

        if name == "DepthOfField":
            stale_comment_fragments = (
                "CANearBoost slider",
                "scatter blur it fed",
                "leaked a residual dither/deband floor",
                "equal perceived focus travel per equal rotation, which is the",
            )
            check(
                not any(fragment in source for fragment in stale_comment_fragments),
                "Depth of Field comments must not retain stale controls or malformed fix notes",
            )
            mouse_uv_start = code.find("float2 EFX_DOF_MouseUV(")
            mouse_uv_body = (
                braced_body(code, mouse_uv_start)
                if mouse_uv_start >= 0 else ""
            )
            check(
                "return saturate((EFX_DOF_MousePoint + 0.5) * ReShade::PixelSize);" in mouse_uv_body,
                "Depth of Field mouse focus must convert window-pixel coordinates to clamped texel-centered UVs",
            )
            ladder_start = code.find("void EFX_DOF_Ladder(")
            polygon_start = code.find("void EFX_DOF_PolygonLadder(")
            anamorphic_start = code.find("void EFX_DOF_AnamorphicLadder(")
            ladder_body = braced_body(code, ladder_start) if ladder_start >= 0 else ""
            polygon_body = braced_body(code, polygon_start) if polygon_start >= 0 else ""
            anamorphic_body = braced_body(code, anamorphic_start) if anamorphic_start >= 0 else ""
            check(
                "[loop]\n    for (int ring = 0; ring < 5; ++ring)" in ladder_body
                and "if (ring < ringCount)" in ladder_body
                and "EFX_DOF_Accumulate(uv + px * direction, spatial, ringCtx, accum, weightSum);" in ladder_body
                and "[loop]\n    for (int ring = 0; ring < 4; ++ring)" in polygon_body
                and "if (ring < ringCount)" in polygon_body
                and "[loop]\n            for (int tap = 0; tap < 16; ++tap)" in polygon_body
                and "if (tap < tapCount)" in polygon_body
                and "[loop]\n    for (int ring = 0; ring < 5; ++ring)" in anamorphic_body
                and "if (ring < ringCount)" in anamorphic_body
                # The anamorphic ladder scales into the ellipse before rotating
                # (uv + dir), so Anamorphic Alignment actually rotates it.
                and "EFX_DOF_Accumulate(uv + dir, ringWeight, ringCtx, accum, weightSum);" in anamorphic_body
                and "float2 scaled = px * dir;" in anamorphic_body,
                "Depth of Field gather ladders must keep bounded rolled loops and one accumulator call site for FXC compatibility",
            )

        resource_entry = policies.get("EchelonFX_" + name)
        check(resource_entry is not None, f"{name}: resource-policy entry is missing")
        if resource_entry is not None:
            check(resource_entry.get("qualityProfiles") == spec["profiles"],
                  f"{name}: resource-policy qualityProfiles differ from the audited workload tiers")
            quality_notes = str(resource_entry.get("notes", ""))
            resource_notes = str(resource_entry.get("notes", ""))
            if name in {"VolumetricFog", "VolumetricDust"}:
                check(
                    "including neutral overrides with None or zero strength" in resource_notes,
                    f"{name}: resource policy must describe USRR eligibility by active local post-processing, not override-toggle state",
                )
            if name == "VolumetricFog":
                check(
                    "Explicit Full/Half/Quarter selections resolve locally without reading Framework resolution controls" in resource_notes
                    and "Global alone reads and inherits Framework Resolution" in resource_notes,
                    "Volumetric Fog resource policy must describe its local-resolution fast path",
                )

            check(
                "Global follows Framework Quality" in quality_notes
                and "Balanced" in quality_notes,
                f"{name}: resource notes must document Global inheritance and the inactive-Framework Balanced fallback",
            )
            declared_textures = texture_descriptors(source)
            policy_texture_entries = (
                list(resource_entry.get("textures", []))
                + list(resource_entry.get("assets", []))
            )
            policy_textures = {
                item.get("name"): item for item in policy_texture_entries
                if isinstance(item, dict) and item.get("name")
            }
            untracked_textures = sorted(set(declared_textures) - set(policy_textures))
            check(
                not untracked_textures,
                f"{name}: direct texture declarations missing from resource-policy: {untracked_textures}",
            )
            descriptor_mismatches = []
            for texture_name, descriptor in declared_textures.items():
                policy_texture = policy_textures.get(texture_name)
                if policy_texture is None:
                    continue
                policy_format = str(policy_texture.get("format", "")).upper()
                if (policy_format != descriptor["format"]
                        or bool(policy_texture.get("pooled", False)) != descriptor["pooled"]):
                    descriptor_mismatches.append(texture_name)
            check(
                not descriptor_mismatches,
                f"{name}: texture format/pooling metadata differs from resource-policy: {descriptor_mismatches}",
            )
            # Keep resource-policy liveness aligned with the technique's
            # declared pass order and every final sampler consumer. These
            # inclusive ranges feed the peak-live memory estimate.
            for texture_name, expected_lifetime in RESOURCE_LIFETIMES.get(
                resource_entry.get("id", ""), {}
            ).items():
                policy_texture = policy_textures.get(texture_name)
                actual_lifetime = (
                    (policy_texture.get("firstPass"), policy_texture.get("lastPass"))
                    if policy_texture is not None else None
                )
                check(
                    actual_lifetime == expected_lifetime,
                    f"{name}/{texture_name}: resource lifetime {actual_lifetime} "
                    f"does not match the audited inclusive pass interval {expected_lifetime}",
                )
            if name in {"VolumetricFog", "VolumetricDust"}:
                notes = resource_entry.get("notes", "")
                check(
                    "four-pass Layer/Resolve/Composite/Store technique remains scheduled when USRR is disabled" in notes
                    and "Resolve exits before reading the contribution surface" in notes
                    and "Store invalidates persistent history" in notes
                    and (name != "VolumetricDust" or "DustHistoryStore" in notes)
                    and (name != "VolumetricFog" or "FogHistoryStore" in notes),
                    f"{name}: resource notes must describe the actual four-pass USRR-off execution path",
                )
                check(
                    "two full-resolution RGBA16F history textures" in notes
                    and "persistent and unpooled" in notes
                    and "shared pooled resolve/weight scratch" in notes,
                    f"{name}: resource notes must account for both persistent histories and shared pooled scratch",
                )
                if name == "VolumetricDust":
                    check(
                        "256x256 RGBA8 mote sprite atlas" in notes
                        and "textured-mote mode" in notes,
                        "Volumetric Dust resource notes must separately account for the optional static sprite atlas",
                    )
            for texture in resource_entry.get("textures", []):
                first = texture.get("firstPass")
                last = texture.get("lastPass")
                if first is not None or last is not None:
                    check(
                        isinstance(first, int) and not isinstance(first, bool)
                        and isinstance(last, int) and not isinstance(last, bool)
                        and 0 <= first <= last < len(pass_names),
                        f"{name}/{texture.get('name')}: invalid inclusive pass lifetime [{first}, {last}]",
                    )


        if name == "AdaptiveLens":
            motion_response_index = pass_names.index("VignetteMotionResponse") if "VignetteMotionResponse" in pass_names else -1
            motion_history_index = pass_names.index("VignetteMotionHistory") if "VignetteMotionHistory" in pass_names else -1
            motion_response_start = code.find("void EFX_AL_MotionResponsePS(")
            motion_response_body = braced_body(code, motion_response_start) if motion_response_start >= 0 else ""
            motion_history_start = code.find("void EFX_AL_MotionHistoryPS(")
            motion_history_body = braced_body(code, motion_history_start) if motion_history_start >= 0 else ""
            check(
                motion_response_index >= 0 and motion_history_index > motion_response_index
                and pass_names.index("VignetteHistoryMeta") > motion_response_index
                and motion_history_index > pass_names.index("VignetteHistoryMeta")
                and bool(motion_response_body) and bool(motion_history_body)
                and "EFX_AL_VignetteHistoryMetaSampler" in motion_response_body
                and "EFX_PreviousFrameIndex(EFX_AL_FrameCount)" in motion_response_body
                and "historyMeta.x" in motion_response_body
                and "historyMeta.y" in motion_response_body
                and "EFX_AL_MotionPreviousSampler" in motion_response_body
                and "const float previousMotion = tex2Dlod(" in motion_response_body
                and "EFX_AL_MotionPreviousSampler, float4(0.5, 0.5, 0.0, 0.0)).g;" in motion_response_body
                and "EFX_FrameTag(previousFrame)" in motion_response_body
                and "EFX_FrameEpoch(previousFrame)" in motion_response_body
                and "if (!historyFresh)" in motion_response_body
                and "void EFX_AL_MotionHistoryPS(" in code
                and "out float2 previousOut : SV_Target" in code
                and "tex2D(EFX_AL_MotionMetricSampler, float2(0.5, 0.5)).r" in motion_history_body
                and "RenderTarget = EFX_AL_MotionPreviousTex" in code,
                "Adaptive Lens vignette motion history must validate the shared previous-frame stamp and refresh RG16F luma/response history",
            )
            check(
                RESOURCE_LIFETIMES["EchelonFX_AdaptiveLens"].get("EFX_AL_MotionPreviousTex")
                    == (motion_response_index, motion_history_index),
                "Adaptive Lens RG16F motion-history lifetime must span previous-frame read and current-frame write",
            )

            motion_response_index = pass_names.index("VignetteMotionResponse") if "VignetteMotionResponse" in pass_names else -1
            shaft_meta_index = pass_names.index("VignetteHistoryMeta") if "VignetteHistoryMeta" in pass_names else -1
            check(
                motion_response_index >= 0 and shaft_meta_index > motion_response_index,
                "Adaptive Lens vignette frame metadata must be refreshed after the previous-frame validation read",
            )
            check(
                RESOURCE_LIFETIMES["EchelonFX_AdaptiveLens"].get("EFX_AL_VignetteHistoryMetaTex")
                    == (motion_response_index, shaft_meta_index),
                "Adaptive Lens one-texel frame metadata lifetime must span vignette validation and refresh",
            )

            pooled_scratch = {
                "EFX_AL_AlInTex", "EFX_AL_AlOutTex",
                "EFX_AL_FlareTex1", "EFX_AL_FlareTex2",
                "EFX_AL_AnamTexA", "EFX_AL_AnamTexB",
                "EFX_AL_ShaftCoarseTex", "EFX_AL_ShaftPivotTex",
                "EFX_AL_ShaftCurrentTex", "EFX_AL_MotionMetricTex",
            }
            persistent = {
                "EFX_AL_ShaftPivotHistTex",
                "EFX_AL_VignetteHistoryMetaTex", "EFX_AL_MotionPreviousTex",
            }
            by_name = {
                item.get("name"): item
                for item in resource_entry.get("textures", [])
                if isinstance(item, dict)
            }
            for texture_name in sorted(pooled_scratch):
                check(texture_pool_flag(source, texture_name) is True,
                      f"{name}/{texture_name}: frame-local scratch must be ReShade-pooled")
                check(texture_name in by_name and by_name[texture_name].get("pooled") is True,
                      f"{name}/{texture_name}: policy must mark frame-local scratch pooled")
            for texture_name in sorted(persistent):
                check(texture_pool_flag(source, texture_name) is False,
                      f"{name}/{texture_name}: cross-frame history must be explicitly unpooled")
                check(texture_name in by_name and by_name[texture_name].get("pooled") is False,
                      f"{name}/{texture_name}: policy must keep cross-frame state unpooled")
            check(
                texture_pool_flag(source, "EFX_AL_MotionPreviousTex") is False
                and by_name.get("EFX_AL_MotionPreviousTex", {}).get("format") == "RG16F"
                and "EFX_AL_VignetteHistoryMetaSampler" in source,
                f"{name}/EFX_AL_MotionPreviousTex: luma/response history must remain persistent RG16F and share the existing 1x1 frame metadata",
            )
            check(texture_pool_flag(source, "EFX_AL_SpriteTex") is None,
                  f"{name}/EFX_AL_SpriteTex: source sprite asset must not be pooled")

            # Keep the source-backed sprite atlas, shader address mapping and
            # resource-policy descriptor on one explicit 4x4 layout contract.
            sprite_asset = next(
                (asset for asset in resource_entry.get("assets", [])
                 if asset.get("name") == "EFX_AL_SpriteTex"),
                None,
            )
            sprite_cell_start = code.find("float3 EFX_AL_SpriteCell(")
            sprite_cell_body = (
                braced_body(code, sprite_cell_start)
                if sprite_cell_start >= 0 else ""
            )
            sprite_first_pass = (
                pass_names.index("FlarePass0") if "FlarePass0" in pass_names else -1
            )
            sprite_last_pass = (
                pass_names.index("AdaptiveLens") if "AdaptiveLens" in pass_names else -1
            )
            check(
                sprite_asset is not None
                and sprite_asset.get("source") == "EchelonFX/EFX_LensSpriteSet.png"
                and sprite_asset.get("width") == 1920
                and sprite_asset.get("height") == 1080
                and sprite_asset.get("depth") == 1
                and sprite_asset.get("format") == "RGBA8"
                and sprite_asset.get("pooled") is False
                and sprite_first_pass >= 0 and sprite_last_pass > sprite_first_pass
                and (sprite_asset.get("firstPass"), sprite_asset.get("lastPass"))
                    == (sprite_first_pass, sprite_last_pass),
                "Adaptive Lens sprite atlas must remain live from FlarePass0 through the final composite",
            )
            check(
                "cellU % 4u" in sprite_cell_body
                and "cellU / 4u" in sprite_cell_body
                and "0.25" in sprite_cell_body
                and "4x4" in source
                and "sixteen 480x270 cells" in (sprite_asset or {}).get("notes", ""),
                "Adaptive Lens shader addressing and resource metadata must agree on sixteen 480x270 cells in a 4x4 atlas",
            )
            dirt_catalog_path = base / "Catalogs" / "EchelonFX_DirtCatalog.fxh"
            try:
                dirt_catalog_source = strip_comments(
                    dirt_catalog_path.read_text(encoding="utf-8")
                )
            except OSError as exc:
                check(False, f"Adaptive Lens dirt catalog dependency unavailable: {exc}")
                dirt_catalog_source = ""
            expected_dirt_names = {
                f"EFX_Catalog_Dirt{index}" for index in range(9)
            }
            catalog_dirt_names = {
                f"EFX_Catalog_Dirt{index}"
                for index in range(9)
                if f"texture2D EFX_Catalog_Dirt{index} " in dirt_catalog_source
            }
            policy_dirt_assets = [
                asset for asset in resource_entry.get("assets", [])
                if str(asset.get("name", "")).startswith("EFX_Catalog_Dirt")
            ]
            policy_dirt_names = {
                asset.get("name") for asset in policy_dirt_assets
            }
            check(
                catalog_dirt_names == expected_dirt_names
                and policy_dirt_names == expected_dirt_names,
                "Adaptive Lens dirt catalog policy must account for every generated 0-8 source texture",
            )
            for asset in policy_dirt_assets:
                check(
                    (asset.get("firstPass"), asset.get("lastPass"))
                        == (sprite_first_pass, sprite_last_pass),
                    f"{name}/{asset.get('name')}: dirt catalog asset must remain live from FlarePass0 through the final composite",
                )
            check(
                (root / "Textures" / "EchelonFX" / "EFX_LensSpriteSet.png").is_file(),
                "Adaptive Lens source-backed sprite atlas must exist under Textures/EchelonFX",
            )

        if name == "VolumetricDust":
            check(
                (root / "Textures" / "EchelonFX" / "EFX_DustMoteSet.png").is_file(),
                "Volumetric Dust source-backed mote atlas must exist under Textures/EchelonFX",
            )
            check(
                (root / "Textures" / "EchelonFX" / "EFX_DustMoteNormalSet.png").is_file()
                and (root / "Textures" / "EchelonFX" / "EFX_DustMoteSet.provenance.json").is_file()
                and (root / "Textures" / "EchelonFX" / "EFX_DustMoteNormalSet.provenance.json").is_file()
                and (root / "qa" / "plugins" / "tools" / "reshade-shader-harness" / "scripts" / "generate-echelonfx-dust-mote-atlas.py").is_file(),
                "Volumetric Dust source-backed mote normal atlas, provenance files and generator must exist",
            )
            dust_layer_history = braced_body(code, code.find("float4 EFX_Dust_USRRLayerPS(")) if "float4 EFX_Dust_USRRLayerPS(" in code else ""
            dust_history_store = braced_body(code, code.find("float4 EFX_Dust_HistoryStorePS(")) if "float4 EFX_Dust_HistoryStorePS(" in code else ""
            check(
                "EFX_RT_TemporalHistory(" in dust_layer_history
                and "EFX_RT_TemporalStoreClamp(" in dust_history_store
                and "RenderTarget = EchelonFX_Dust_History;" in code
                and 'ui_category_order = "Volumetric Dust\\0Dust Haze\\0Dust Mote\\0Blending\\0Film Grain\\0Depth Buffer\\0Ray Tracing\\0Adaptive Sampling\\0Motion Vectors\\0Debanding & Dithering\\0Debug\\0"' in code,
                "Volumetric Dust must consume the published motion vectors through the shared temporal history/store chain with the Motion Vectors group after Adaptive Sampling",
            )

        if name == "VolumetricFog":
            fog_layer_history = braced_body(code, code.find("float4 EFX_Fog_USRRLayerPS(")) if "float4 EFX_Fog_USRRLayerPS(" in code else ""
            fog_history_store = braced_body(code, code.find("float4 EFX_Fog_HistoryStorePS(")) if "float4 EFX_Fog_HistoryStorePS(" in code else ""
            check(
                "EFX_RT_TemporalHistory(" in fog_layer_history
                and "EFX_RT_TemporalStoreClamp(" in fog_history_store
                and "RenderTarget = EchelonFX_Fog_History;" in code
                and 'ui_category_order = "Volumetric Fog\\0Blending\\0Film Grain\\0Depth Buffer\\0Ray Tracing\\0Adaptive Sampling\\0Motion Vectors\\0Debanding & Dithering\\0Debug\\0"' in code,
                "Volumetric Fog must consume the published motion vectors through the shared temporal history/store chain with the Motion Vectors group after Adaptive Sampling",
            )

        prefix = spec["prefix"]
        for suffix in spec["overrides"]:
            control = uniforms.get(prefix + "Override" + suffix)
            check(
                control is not None and control[1].lower() == "false",
                f"{name}: {prefix}Override{suffix} must exist and default off",
            )

        if "Blend" in spec["overrides"]:
            check(
                re.search(r"EFX_Kernel_PickI\s*\(\s*" + re.escape(prefix) + r"OverrideBlend", code) is not None
                and re.search(r"EFX_Kernel_PickF\s*\(\s*" + re.escape(prefix) + r"OverrideBlend", code) is not None,
                f"{name}: Blend Mode and Opacity must inherit Framework values when override is off",
            )
        check(
            re.search(r"EFX_Kernel_DepthState\s*\(\s*" + re.escape(prefix) + r"OverrideDepth", code) is not None
            and "EFX_Kernel_DepthGateD(" in code,
            f"{name}: Depth Buffer must use shared state and a regional depth gate",
        )
        if "Grain" in spec["overrides"]:
            check(
                "EFX_Kernel_GrainState(" in code and "EFX_Kernel_FilmGrainDelta(" in code,
                f"{name}: Film Grain must use the shared state and delta resolvers",
            )
            check(
                "float4 EFX_FW10 = 0.0.xxxx;" in code
                and "float4 EFX_FW11 = 0.0.xxxx;" in code
                and "EFX_Kernel_Texel(10)" not in code
                and "EFX_Kernel_Texel(11)" not in code,
                f"{name}: local Film Grain must use local controls and avoid redundant Framework grain-texel reads",
            )
        if "DD" in spec["overrides"]:
            check(
                "EFX_Kernel_DebandDitherState(" in code
                and ("EFX_Kernel_DebandDitherScoped(" in code or "ddScope" in code or "lensPresence" in code),
                f"{name}: local Debanding/Dithering must be scoped to effect contribution",
            )

        # Local post-processing must follow the actual effect contribution,
        # not merely the selected depth band. This guards the per-effect
        # contract independently of the shared resolver and UI tooltips.
        regional_scope_contracts = {
            "DepthOfField": (
                "const float fringeGate = depthRegion * defocusGate;" in code
                and "EFX_DOF_OverrideGrain && dofPresence > 0.0" in code
                and "const float ddScope = ddPreview ? 1.0 : (EFX_DOF_OverrideDD ? saturate(dofPresence * depthRegion) : 0.0);" in code
            ),
            "AdaptiveLens": (
                "EFX_CompositeScoping(activeBlend, opacity, region, lensPresence," in code
                and "lensPresenceMask > 0.0 && region > 0.0" in code
                and "EFX_AL_OverrideGrain && lensPresence > 0.0" in code
                and "saturate(region * lensPresence)" in code
            ),
            "VolumetricFog": (
                "float effectiveRegion = (blendMode != 0) ? region * fogPresence : region;" in code
                and "const float grainPresence = (blendMode != 0) ? 1.0 : fogPresence;" in code
                and "saturate(region * fogPresence)" in code
            ),
            "VolumetricDust": (
                "float effectiveRegion = (blendMode != 0) ? region * dustPresence : region;" in code
                and "const float grainPresence = (blendMode != 0) ? 1.0 : dustPresence;" in code
                and "saturate(region * dustPresence)" in code
            ),
        }
        check(
            regional_scope_contracts.get(name, False),
            f"{name}: local blend/CA/grain/DD must be confined to the active effect contribution and resolved depth region",
        )
        if "CA" in spec["overrides"]:
            check(prefix + "OverrideCA" in code,
                  f"{name}: local Chromatic Aberration override is not connected")
        if "RT" in spec["overrides"]:
            check("EFX_Kernel_RTState(" + prefix + "OverrideRT" in code,
                  f"{name}: Ray Tracing must resolve local or Framework state")
        if name in {"VolumetricFog", "VolumetricDust"}:
            check(
                "EFX_Spatial_HybridMouseSurface" in spatial_code
                and "EFX_Spatial_HybridMouseOffsetPerDepth(" not in spatial_code
                and "EFX_RT_NormalFromPositions(" in spatial_code
                and 'source = "mousepoint"' in camera_projection_code,
                f"{name}: Receiver-Tangent must share ReShade mouse input and depth-derived normal reconstruction",
            )
            fov_source_control = uniforms.get(prefix + "FOVSource")
            fov_source_tooltip = (
                metadata_string(fov_source_control[0], "ui_tooltip")
                if fov_source_control else ""
            )
            camera_helper = (
                "EFX_Fog_CameraTangentPair"
                if name == "VolumetricFog" else "EFX_Dust_CameraTangentPair"
            )
            check(
                f"const bool rtControlsNeeded = !{prefix}OverrideRT && EFX_FWActive;" in code
                and f"const bool frameworkFovNeeded = EFX_FWActive && {prefix}FOVSource == 0;" in code
                and "float4 EFX_FW7RT = (rtControlsNeeded || frameworkFovNeeded)" in code
                and "float4 EFX_FW8RT = rtControlsNeeded ?" in code
                and f"{camera_helper}(EFX_FWActive, EFX_FW7RT.z" in code
                and "independent of the Ray Tracing override." in fov_source_tooltip,
                f"{name}: Framework FOV inheritance must remain available and documented when local RT override is enabled",
            )
        if "AS" in spec["overrides"]:
            check("EFX_Kernel_AdaptiveSamplingState(" + prefix + "OverrideAS" in code,
                  f"{name}: Adaptive Sampling must resolve local or Framework state")
        if spec.get("rt_map"):
            mapping_function = f"int {spec['rt_map']}()"
            mapping_macro = f"#define {prefix}RTImplementation {spec['rt_map']}()"
            function_position = code.find(mapping_function)
            macro_position = code.find(mapping_macro)
            check(
                stable_mapping(source, spec["rt_map"]) == RT_STABLE_IDS
                and function_position >= 0
                and macro_position > function_position,
                f"{name}: RT selector must preserve saved-preset IDs and apply the UI-to-internal mapping before later dispatch code",
            )

        if spec.get("ca_map"):
            mapping_function = f"int {spec['ca_map']}()"
            mapping_macro = f"#define {prefix}CA {spec['ca_map']}()"
            function_position = code.find(mapping_function)
            macro_position = code.find(mapping_macro)
            check(
                stable_mapping(source, spec["ca_map"]) == CA_STABLE_IDS
                and function_position >= 0
                and macro_position > function_position,
                f"{name}: CA selector must preserve saved-preset IDs and map them to the shared CA implementation order",
            )

    kernel_path = base / "Core" / "EchelonFX_Kernel.fxh"
    try:
        kernel = strip_comments(kernel_path.read_text(encoding="utf-8"))
    except OSError as exc:
        check(False, f"shared Kernel include unavailable: {exc}")
        kernel = ""
    check(
        "return useLocal ? localValue : (frameworkActive ? globalValue : fallback);" in kernel,
        "shared override resolver must inherit Framework values then shipped fallback",
    )
    quality_start = kernel.find("int EFX_Kernel_Quality(")
    quality_body = braced_body(kernel, quality_start) if quality_start >= 0 else ""
    check(
        "local != EFX_QUALITY_GLOBAL" in quality_body
        and "frameworkActive ? globalQuality : fallback" in quality_body,
        "Global quality must resolve through Framework quality",
    )

    # The shared Framework is a direct dependency of every effect's Global
    # quality route. Keep its public tier order, default and UI description
    # under the same deterministic source-contract audit as the four effects.
    framework_path = base / "Core" / "EchelonFX_Framework.fx"
    try:
        framework_source = strip_comments(framework_path.read_text(encoding="utf-8"))
    except OSError as exc:
        check(False, f"shared Framework source unavailable: {exc}")
        framework_source = ""
    framework_uniforms = parse_uniforms(framework_source)
    framework_quality = framework_uniforms.get("EFX_Framework_Quality")
    framework_quality_tooltip = (
        metadata_string(framework_quality[0], "ui_tooltip")
        if framework_quality else ""
    )
    framework_quality_lines = framework_quality_tooltip.splitlines()
    check(
        framework_quality is not None
        and selector_items(framework_quality[0])
            == ["Performance", "Balanced", "Quality", "Ultra"]
        and framework_quality[1] == "1"
        and "Global" in framework_quality_tooltip,
        "Framework Quality must publish the four shared tiers and document Global inheritance",
    )
    check(
        bool(framework_quality_tooltip.strip())
        and 1 <= len(framework_quality_lines) <= 6
        and all(len(line) <= 68 for line in framework_quality_lines)
        and "*****" not in framework_quality_tooltip,
        "Framework Quality tooltip must be concise, readable and free of banner text",
    )

    debug_cached_start = kernel.find("float4 EFX_DebugOutputCached(")
    debug_cached_body = braced_body(kernel, debug_cached_start) if debug_cached_start >= 0 else ""
    debug_wrapper_start = kernel.find("float4 EFX_DebugOutput(")
    debug_wrapper_body = braced_body(kernel, debug_wrapper_start) if debug_wrapper_start >= 0 else ""
    check(
        "screenshotState.w > 0.5" in debug_cached_body
        and "EFX_Kernel_Texel(9)" not in debug_cached_body
        and "const float4 screenshotState = (debugMode >= 2 && frameworkActive)" in debug_wrapper_body
        and "EFX_Kernel_Texel(9)" in debug_wrapper_body
        and "EFX_DebugOutputCached(" in debug_wrapper_body,
        "Shared debug output must guard screenshot-state lookup in the wrapper and pass it to the cached compositor",
    )
    dof = strip_comments(sources.get("DepthOfField", ""))
    lens = strip_comments(sources.get("AdaptiveLens", ""))
    dof_source = sources.get("DepthOfField", "")
    check(
        '#include "../Core/EchelonFX_RadianceReservoir.fxh"' not in dof_source
        and "USRR" not in dof
        and "EFX_DOF_Ladder(" in dof
        and "EFX_DOF_PolygonLadder(" in dof,
        "Depth of Field must retain deterministic CoC gather kernels without allocating radiance-reservoir history",
    )

    shaft_tint_mode = re.search(
        r'uniform\s+int\s+EFX_AL_ShaftTintMode\s*<(?P<meta>[^>]+)>\s*=\s*5\s*;',
        lens,
        re.S,
    )
    expected_shaft_tint_items = [
        "Natural", "Chroma", "Chromaticity Luma",
        "Luminance Hue", "Source", "Custom",
    ]
    shaft_tint_items = (
        selector_items(shaft_tint_mode.group("meta"))
        if shaft_tint_mode is not None else []
    )
    check(
        shaft_tint_mode is not None
        and metadata_string(shaft_tint_mode.group("meta"), "ui_category") == "Lens Flare"
        and metadata_string(shaft_tint_mode.group("meta"), "ui_label") == "Shaft Tint Mode"
        and shaft_tint_items == expected_shaft_tint_items
        and lens.find('ui_label = "Shaft Tint Mode"') < lens.find('ui_label = "Shaft Atmospheric Tint"')
        and "settings.tintMode = clamp(EFX_AL_ShaftTintMode, 0, 5);" in lens,
        "Adaptive Lens Shaft Tint Mode must expose the six ordered Scene Color presets above its Custom tint control",
    )
    shaft_core_path = base / "Core" / "EchelonFX_LightShaftCore.fxh"
    try:
        shaft_core = strip_comments(shaft_core_path.read_text(encoding="utf-8"))
    except OSError as exc:
        check(False, f"Adaptive Lens shared shaft-color resolver unavailable: {exc}")
        shaft_core = ""
    try:
        virtual_lights_source = (
            base / "Lighting" / "EchelonFX_VirtualLights.fx"
        ).read_text(encoding="utf-8")
        virtual_lights = strip_comments(virtual_lights_source)
    except OSError as exc:
        check(False, f"Virtual Lights shaft-tint source unavailable: {exc}")
        virtual_lights = ""
    check(
        '#include "EchelonFX_SceneColor.fxh"' in shaft_core
        and "EFX_ResolveColorPreset(" in shaft_core
        and "EFX_VCore_LocalChroma(" in shaft_core
        and "const float3 selectedTint = EFX_ResolveColorPreset(" in shaft_core
        and "EFX_SampleColor(lightUV).rgb" in shaft_core
        and "tintMode == EFX_PRESET_CUSTOM" in shaft_core
        and "shaft *= lerp(1.0.xxx, selectedTint / tintLuma, tintStrength);" in shaft_core
        and "settings.tintMode = -1;" in virtual_lights,
        "Shared shaft tint presets must use Scene Color while Virtual Lights keeps its legacy tint path",
    )

    # Adaptive Lens runs a fixed, 1/16-resolution bright-pass plus twelve
    # separable Gaussian diffusion iterations for the ambient-dirt field.
    # Keep the disabled/zero-magnitude path lazy: all three pixel shaders must
    # return a neutral result before any full-resolution or ping-pong samples.
    ambient_dirt_passes = re.findall(
        r"\bpass\s+(AmbientDirt(?:BrightPass|[HV]\d+))\b", lens
    )
    expected_ambient_dirt_passes = ["AmbientDirtBrightPass"] + [
        pass_name
        for iteration in range(1, 13)
        for pass_name in (f"AmbientDirtH{iteration}", f"AmbientDirtV{iteration}")
    ]
    check(
        ambient_dirt_passes == expected_ambient_dirt_passes,
        "Adaptive Lens ambient-dirt diffusion must retain its ordered bright-pass and 12 H/V iterations",
    )
    quality_metadata = re.search(
        r"uniform\s+int\s+EFX_AL_Quality\s*<(?P<meta>.*?)>\s*=\s*1\s*;",
        lens,
        re.DOTALL,
    )
    check(
        quality_metadata is not None
        and "Global follows Framework Quality" in quality_metadata.group("meta")
        and "Global falls back to Balanced" in quality_metadata.group("meta"),
        "Adaptive Lens Quality tooltip must document Global inheritance and Balanced fallback",
    )
    for issue in ambient_dirt_texel_contract_issues(lens):
        check(False, f"Adaptive Lens: {issue}")
    no_depth_texel1_functions = (
        "EFX_AL_AlDetectHigh", "EFX_AL_AlHGB", "EFX_AL_AlVGB",
        "EFX_AL_AnamSoftPS", "EFX_AL_ChapmanSourcePS", "EFX_AL_FlarePS",
        "EFX_AL_FlareBlurV", "EFX_AL_FlareBlurH",
    )
    for issue in kernel_texel1_read_contract_issues(lens, no_depth_texel1_functions):
        check(False, f"Adaptive Lens: {issue}")
    for function_name, sample_expression, zero_assignment in (
        ("EFX_AL_AlDetectHigh", "EFX_SampleColor(texcoord)", "x = 0;"),
        ("EFX_AL_AlHGB", "tex2D(EFX_AL_AlInSampler", "hgb = 0;"),
        ("EFX_AL_AlVGB", "tex2D(EFX_AL_AlOutSampler", "vgb = 0;"),
    ):
        function_start = lens.find("void " + function_name + "(")
        function_body = (
            braced_body(lens, function_start) if function_start >= 0 else ""
        )
        bypass_position = function_body.find("EFX_AL_AmbientDirtLightInt <= 0.0 && debugMode != 7")
        zero_position = function_body.find(zero_assignment)
        return_position = function_body.find("return;", zero_position)
        sample_position = function_body.find(sample_expression)
        check(
            function_start >= 0
            and "if (!EFX_AL_Enable || !EFX_AL_UseAmbientDirt" in function_body
            and bypass_position >= 0
            and zero_position > bypass_position
            and return_position > zero_position
            and sample_position > return_position,
            f"Adaptive Lens {function_name} must zero-return before sampling when ambient dirt is inactive",
        )

    lens_pixel_start = lens.find("float4 EFX_AL_Pixel(")
    lens_pixel_body = braced_body(lens, lens_pixel_start) if lens_pixel_start >= 0 else ""
    check(
        "screenshotStateNeeded" in lens_pixel_body
        and "const float caSpread = EFX_AL_OverrideCA ? max(EFX_AL_CASpread, 0.0) : 1.0;" in lens_pixel_body
        and "caNeedsFrameworkSpread" not in lens_pixel_body
        and "EFX_DebugOutputCached(" in lens_pixel_body
        and "EFX_Kernel_Texel(9).w" not in lens_pixel_body,
        "Adaptive Lens must reuse Framework texel 9 across screenshot and debug output and keep CA spread local",
    )
    scoped_start = kernel.find("float4 EFX_Kernel_DebandDitherScoped(")
    scoped_body = braced_body(kernel, scoped_start) if scoped_start >= 0 else ""
    check(
        "if (scope > 0.0)" in scoped_body and "result = (scope >= 1.0)" in scoped_body,
        "scoped Debanding/Dithering must skip zero-contribution regions and blend partial regions",
    )



    # The light-shaft algorithm is a shared Core module. The effect owns
    # only its source/pivot resources and Framework policy; sampling and
    # source-specific gating remain at the call site.
    shaft_core_path = base / "Core" / "EchelonFX_LightShaftCore.fxh"
    try:
        shaft_core_source = shaft_core_path.read_text(encoding="utf-8")
        shaft_core = strip_comments(shaft_core_source)
    except OSError as exc:
        check(False, f"shared Light Shaft Core unavailable: {exc}")
        shaft_core_source = ""
        shaft_core = ""
    shaft_adapter_start = lens.find("float3 EFX_AL_LightShafts(")
    shaft_adapter = braced_body(lens, shaft_adapter_start) if shaft_adapter_start >= 0 else ""
    shaft_track_start = lens.find("void EFX_AL_ShaftTrackPS(")
    shaft_track_body = braced_body(lens, shaft_track_start) if shaft_track_start >= 0 else ""
    shaft_resolve_start = shaft_core.find("float3 EFX_LightShaft_ResolveField(")
    shaft_resolve_body = braced_body(shaft_core, shaft_resolve_start) if shaft_resolve_start >= 0 else ""
    check(
        '#include "../Core/EchelonFX_LightShaftCore.fxh"' in lens
        and "const int shaftTaps = EFX_LightShaft_QualityTapCount(qualityLadder);" in shaft_adapter
        and "EFX_LightShaft_AdaptiveTapCount(" not in shaft_adapter
        and "EFX_LightShaft_InverseZoomScale(" in shaft_adapter
        and "EFX_LightShaft_ZoomStep(" in shaft_adapter
        and "EFX_LightShaft_ResolveField(" in shaft_adapter
        and "EFX_AL_ShaftResolvePS" in lens
        and "EFX_AL_ShaftTemporalPS" not in lens
        and "EFX_AL_ShaftHistorySavePS" not in lens,
        "Adaptive Lens must use fixed quality-tier shaft taps and a current-frame resolve without temporal accumulation passes",
    )
    check(
        "settings.fovSource = 0;" in shaft_adapter
        and "settings.customFov = 90.0;" in shaft_adapter
        and "settings.fovAxis = 0;" in shaft_adapter
        and "settings.frameworkFov = frameworkFovNeeded ? framework7.z : 90.0;" in shaft_adapter
        and "const bool frameworkOcclusionNeeded" in shaft_adapter
        and "(!settings.frameworkActive || framework7.x > 0.5)" in shaft_adapter,
        "Adaptive Lens must use automatic Framework projection internally without exposing per-effect FOV controls",
    )
    check(
        not any(name in lens for name in (
            "EFX_AL_ShaftFOVSource", "EFX_AL_ShaftCustomFOV", "EFX_AL_ShaftFOVAxis",
            "EFX_AL_ShaftAdaptiveSampling", "EFX_AL_ShaftTemporalWeight",
            "EFX_AL_ShaftTemporalDepthThreshold", "EFX_AL_ShaftMotionConfidence",
        )),
        "Adaptive Lens must not expose redundant FOV, adaptive-sampling or per-pixel temporal controls",
    )
    highlight_core_path = base / "Core" / "EchelonFX_HighlightCore.fxh"
    try:
        highlight_core = strip_comments(highlight_core_path.read_text(encoding="utf-8"))
    except OSError as exc:
        check(False, f"shared Highlights Core unavailable: {exc}")
        highlight_core = ""
    check(
        "3.0 * (depthTR - depthTL)" in highlight_core
        and "EFX_Highlight_LoadEdgeCache(" in highlight_core
        and "dilationContribution * (1.0 - 0.35 * saturate(blur))" in highlight_core
        and "saturate(spread) <= 0.0" in highlight_core
        and "(s <= 0.0 && bl <= 0.0)" in highlight_core
        and "dot(n, l)" in highlight_core,
        "Shared Highlights Core must provide Scharr edge evidence, pooled samples, non-cancelling dilation, independent bloom and optional surface response",
    )
    check(
        "struct EFX_LightShaft_Settings" in shaft_core
        and "EFX_LightShaft_QualityTapCount(" in shaft_core
        and "EFX_LightShaft_TemporalResolve(" not in shaft_core
        and "EFX_LightShaft_TemporalEdgeConfidence(" not in shaft_core
        and "EFX_LightShaft_BrightSourceWeight(" in shaft_core
        and "EFX_LightShaft_ApplyBrightSourceExtinction(" in shaft_core
        and "EFX_LightShaft_SourceUV(" in shaft_core
        and "EFX_LightShaft_TrackingPriorWeight(" in shaft_core
        and "EFX_LightShaft_SmoothPivot(" in shaft_core
        and "EFX_LightShaft_ScreenBlend(" in shaft_core
        and '#include "EchelonFX_Noise.fxh"' in shaft_core
        and '#include "EchelonFX_RayTracingOptical.fxh"' not in shaft_core
        and "EFX_AL_" not in shaft_core,
        "Light Shaft Core must expose reusable effect-independent sampling and composition math without Adaptive Lens temporal-history helpers",
    )
    shaft_shape_start = shaft_core.find("float3 EFX_LightShaft_ShapeAverage(")
    shaft_shape_body = braced_body(shaft_core, shaft_shape_start) if shaft_shape_start >= 0 else ""
    check(
        "log2(luminance)" in shaft_shape_body
        and "clamp(logLuminance * exponent, -120.0, 120.0)" in shaft_shape_body
        and "exp2(shapedLogLuminance - logLuminance)" in shaft_shape_body
        and "pow(luminance, exponent)" not in shaft_shape_body,
        "Light Shaft Core curve shaping must stay finite for extreme HDR radiance",
    )
    check(
        "EFX_Highlight_SampleEdge(" in shaft_resolve_body
        and "settings.highlightQuality" in shaft_resolve_body
        and "settings.highlightSurfaceResponse" in shaft_resolve_body
        and "EFX_Highlight_BoostFactor(" in shaft_resolve_body
        and "EFX_LightShaft_PathOcclusion(" in shaft_resolve_body
        and "EFX_LightShaft_HGPhaseRatio(" in shaft_resolve_body
        and "EFX_LightShaft_ExpectedPathDepth(" in shaft_core,
        "Light Shaft Core must use shared highlights, depth-aware path occlusion and optional Virtual Lights scattering",
    )
    shaft_coarse_start = lens.find("void EFX_AL_ShaftCoarsePS(")
    shaft_coarse_body = braced_body(lens, shaft_coarse_start) if shaft_coarse_start >= 0 else ""
    shaft_resolve_ps_start = lens.find("void EFX_AL_ShaftResolvePS(")
    shaft_resolve_ps_body = braced_body(lens, shaft_resolve_ps_start) if shaft_resolve_ps_start >= 0 else ""
    vignette_meta_start = lens.find("void EFX_AL_VignetteHistoryMetaPS(")
    vignette_meta_body = braced_body(lens, vignette_meta_start) if vignette_meta_start >= 0 else ""
    check(
        "shaftOut = float4(0.0.xxx, 1.0);" in shaft_resolve_ps_body
        and shaft_resolve_ps_body.find("EFX_AL_ShaftTrackingActive()")
            < shaft_resolve_ps_body.find("EFX_SampleDepth(texcoord)")
        and "const bool depthNeeded = EFX_AL_ShaftOcclusionThickness > 0.0" in shaft_resolve_ps_body
        and "abs(EFX_AL_ShaftAnisotropy) > 1.0e-5" in shaft_resolve_ps_body
        and "EFX_AL_ShaftExtinction > 0.0" in shaft_resolve_ps_body
        and "abs(EFX_AL_ShaftAnisotropy) > 1.0e-5" in shaft_coarse_body
        and "EFX_AL_ShaftExtinction > 0.0" in shaft_coarse_body
        and "if (depthNeeded)" in shaft_resolve_ps_body,
        "Half-resolution shaft resolve must bypass inactive shafts and fetch receiver depth only for active depth consumers",
    )
    check(
        "if (EFX_AL_ShaftOcclusionThickness > 0.0" in shaft_coarse_body
        and "sourceDepth = EFX_SampleDepth(texcoord);" in shaft_coarse_body,
        "Shaft source reduction must avoid depth sampling when occlusion and edge highlights are disabled",
    )
    check(
        "EFX_FrameTag(frameCount)" in vignette_meta_body
        and "EFX_FrameEpoch(frameCount)" in vignette_meta_body
        and "EFX_AL_ShaftPivotSampler" not in vignette_meta_body
        and "EFX_AL_LightShaftIntensity" not in vignette_meta_body,
        "Vignette frame metadata must remain independent of shaft activation and pivot resources",
    )
    check(
        "if (score > bestScore)" in shaft_track_body
        and "pivot = cellUV;" in shaft_track_body
        and "sourceDepth = cell.g;" in shaft_track_body
        and "sourceScore = bestScore;" in shaft_track_body
        and "EFX_LightShaft_TrackingPriorWeight(" in shaft_track_body
        and "EFX_LightShaft_SmoothPivot(" in shaft_track_body
        and "EFX_AL_ShaftManualX" in shaft_track_body
        and "EFX_AL_ShaftManualY" in shaft_track_body
        and "sourceMode == 2" in shaft_track_body
        and "EFX_AL_ShaftPivotHistSampler" in shaft_track_body
        and "EFX_AL_ShaftTrackingActive()" in shaft_track_body
        and "pivotOut = float4(pivot, sourceDepth, sourceValid > 0.0 ? 1.0 : (heldFromTrusted ? -1.0 : 0.0));" in shaft_track_body
        and "EFX_Motion_" not in shaft_track_body
        and "historyMeta" not in shaft_track_body
        and "weightedPosition" not in shaft_track_body,
        "Shaft tracking must select the strongest coarse source, support manual positioning and smooth only the 1x1 pivot without motion reprojection",
    )
    shaft_path_start = shaft_core.find("float EFX_LightShaft_PathOcclusion(")
    shaft_path_body = braced_body(shaft_core, shaft_path_start) if shaft_path_start >= 0 else ""
    check(
        "EFX_SampleDepth is normalized linear depth [0,1]" in shaft_core_source
        and "lerp(saturate(receiverDepth), saturate(sourceDepth), saturate(segmentT))" in shaft_core
        and "const float sampledDepth = EFX_SampleDepth(sampleUV);" in shaft_path_body,
        "Shaft path visibility must use the normalized-linear-depth contract",
    )
    check(
        "settings.frameIndex = 0.0;" in shaft_adapter
        and "const float framePhase = settings.frameIndex" in shaft_resolve_body
        and "framePhase * 0.6180339887" in shaft_resolve_body,
        "Adaptive Lens must pin shared shaft occlusion jitter to its original stable per-pixel pattern",
    )
    check(
        "EFX_AL_ShaftTintStrength" in lens
        and "const float3 requestedTint = max(EFX_AL_ShaftTint, 0.0);" in shaft_adapter
        and "const float requestedTintLuma = EFX_Luma(requestedTint);" in shaft_adapter
        and "settings.tintColor = (requestedTintLuma > 1.0e-4)" in shaft_adapter
        and "settings.tintStrength = EFX_AL_ShaftTintStrength" in shaft_adapter
        and "settings.anisotropy = EFX_AL_ShaftAnisotropy;" in shaft_adapter
        and "settings.extinction = EFX_AL_ShaftExtinction;" in shaft_adapter,
        "Adaptive Lens must retain shaft tint and expose the shared anisotropy/extinction controls",
    )
    shaft_source_mode_uniform = re.search(
        r'uniform\s+int\s+EFX_AL_ShaftSourceMode\s*<(?P<meta>[^>]*)>',
        lens,
        re.S,
    )
    check(
        shaft_source_mode_uniform is not None
        and selector_items(shaft_source_mode_uniform.group("meta"))
        == ["Associated Bright Source", "Brightest Scene Source", "Manual Screen Position"],
        "Adaptive Lens shaft source mode must expose associated, brightest and manual source selection",
    )
    check(
        all(name in lens for name in (
            "EFX_AL_ShaftSourceMode", "EFX_AL_ShaftManualX", "EFX_AL_ShaftManualY",
            "EFX_AL_ShaftSourceThreshold", "EFX_AL_ShaftSourceKnee",
            "EFX_AL_ShaftTrackingStrength", "EFX_AL_ShaftTrackingStability",
            "EFX_AL_ShaftTrackingRadius", "EFX_AL_ShaftTrackingSmoothing",
            "EFX_AL_ShaftAnisotropy", "EFX_AL_ShaftBrightSourceExtinction",
            "EFX_AL_ShaftExtinction",
        ))
        and "EFX_AL_ShaftTrackingActive()" in shaft_coarse_body
        and "EFX_AL_ShaftTrackingActive()" in shaft_resolve_ps_body
        and "EFX_AL_ShaftTrackingStrength > 0.0" in lens
        and "EFX_AL_ShaftBrightSourceExtinction" in shaft_coarse_body
        and "EFX_LightShaft_ApplyBrightSourceExtinction(" in shaft_coarse_body,
        "Adaptive Lens shaft-source controls must be wired through the existing current-frame passes with a zero-strength bypass",
    )
    check(
        "EFX_AL_ShaftCurrentTex" in lens
        and "EFX_AL_ShaftCurrentSampler" in lens
        and "float3 EFX_AL_ShaftUpsample(float2 uv)" in lens
        and "tex2D(EFX_AL_ShaftCurrentSampler, EFX_ClampUV(uv)).rgb" in lens
        and "EFX_AL_VignetteHistoryMetaTex" in lens
        and "EFX_AL_ShaftPivotHistTex" in lens
        and "EFX_AL_ShaftHistoryNextTex" not in lens
        and "EFX_AL_ShaftHistoryTex" not in lens
        and "ShaftTemporal" not in lens
        and "ShaftHistorySave" not in lens,
        "Adaptive Lens must retain only the current shaft field and the minimal pivot/vignette metadata histories",
    )
    check(
        "return (qualityLadder <= 0) ? 9" in shaft_core
        and "(qualityLadder == 1) ? 13" in shaft_core
        and "(qualityLadder == 2) ? 17 : 21" in shaft_core,
        "Light Shaft Core must preserve Performance/Balanced/Quality/Ultra tap tiers",
    )

    # The raw anamorphic field remains available for a separate sharp core.
    # Chapman temporarily reuses FlareTex2, which is overwritten only after
    # FlarePass0 has consumed the defocused source.
    core_start = lens.find("float4 EFX_AL_AnamorphicCoreSample(")
    core_body = braced_body(lens, core_start) if core_start >= 0 else ""
    span_start = lens.find("float EFX_AL_AnamorphicSpanPixels(")
    span_body = braced_body(lens, span_start) if span_start >= 0 else ""
    softness_start = lens.find("void EFX_AL_AnamSoftPS(")
    softness_body = braced_body(lens, softness_start) if softness_start >= 0 else ""
    source_start = lens.find("void EFX_AL_AnamSourcePS(")
    source_body = braced_body(lens, source_start) if source_start >= 0 else ""
    check(
        all(token in core_body for token in (
            "EFX_AL_AnamASampler", "EFX_AL_AnamorphicWidth",
            "EFX_AL_AnamorphicCoreIntensity", "normalProbe",
            "bridgeOffset", "EFX_AL_AnamorphicStreakMode",
        )) and "lensflareSample += anamorphicCore.rgb" in lens,
        "Adaptive Lens anamorphic core must survive the shared flare blur",
    )
    check(
        "exp2(ratio / 6.0)" in span_body
        and "screenLimit" in span_body
        and "EFX_AL_AnamorphicRatio" in span_body,
        "Anamorphic Ratio must map its full signed range to bounded geometric stretch",
    )
    streak_pass_start = lens.find("void EFX_AL_AnamStreakPS(")
    streak_pass_body = braced_body(lens, streak_pass_start) if streak_pass_start >= 0 else ""
    check(
        "pow(max(u, 0.0), 1.4)" in lens and "tapT[k - 1] = t" in lens
        and "float4(tapT[slot], w[slot])" in lens
        and "tex2Dlod(EFX_AL_AnamorphicTableSampler" in lens
        and "const float3 ring = anamCAActive" in lens
        and "tapT[j - 1]" not in streak_pass_body
        and "float kAvg[20];" not in streak_pass_body,
        "Anamorphic tap spacing and weights must be baked per frame into the 20-texel table (spacing denser toward the tail than quadratic) and fetched per tap",
    )
    check(
        "EFX_AL_AnamorphicRectangularity" in source_body
        and "EFX_AL_AnamorphicSourceAspect" in source_body
        and "sourceAxis" in source_body and "sourceNormal" in source_body,
        "Anamorphic source footprint must support rotated rectangular aspect shaping",
    )
    check(
        "crossExponent = lerp(2.0, 8.0" in softness_body
        and "axis * ReShade::PixelSize" in softness_body
        and "normal * ReShade::PixelSize" in softness_body,
        "Anamorphic softness must use a flat-top cross-section and rotated pixel-space bridge",
    )
    width_declaration = re.search(
        r"uniform\s+float\s+EFX_AL_AnamorphicWidth\s*<([^>]*)>",
        lens,
        re.S,
    )
    check(
        width_declaration is not None
        and "ui_min = 0.25" in width_declaration.group(1)
        and "ui_max = 8.0" in width_declaration.group(1)
        and "uniform float EFX_AL_AnamorphicKernelSoftness" in lens,
        "Streak Width must expose fine pixel control independently from kernel softness",
    )
    check(
        "sampler EFX_AL_Flare2Sampler" in lens
        and "EFX_AL_Flare2Sampler" in lens[lens.find("float3 EFX_AL_GetDistortedFocusTex("):lens.find("void EFX_AL_AnamSourcePS(")]
        and "sampler EFX_AL_ChapmanSampler" not in lens
        and "PixelShader = EFX_AL_ChapmanSourcePS; RenderTarget = EFX_AL_FlareTex2" in lens,
        "Chapman source must reuse FlareTex2 so AnamTexA remains available for the sharp core",
    )
    check(
        "EFX_AL_AnamorphicHaloIntensity" in lens
        and "EFX_AL_AnamorphicSpriteMaskStrength" in lens
        and "EFX_AL_AnamorphicTailFalloff" in lens,
        "Anamorphic halo, lens-surface texture and tail-falloff controls must be connected",
    )

    streak_mode_decl = re.search(
        r"uniform\s+int\s+EFX_AL_AnamorphicStreakMode\s*<([^>]*)>\s*=\s*1\s*;",
        lens,
        re.S,
    )
    check(
        streak_mode_decl is not None
        and 'ui_label = "Streak Mode"' in streak_mode_decl.group(1)
        and 'ui_type = "combo"' in streak_mode_decl.group(1)
        and r'ui_items = "Clean Optical Streak\0Textured Lens-Surface\0"' in streak_mode_decl.group(1)
        and lens.count("EFX_AL_AnamorphicStreakMode == 1") == 2,
        "Streak Mode must offer clean optical and textured lens-surface choices, with sprite sampling gated to the textured mode",
    )
    texture_strength_decl = re.search(
        r"uniform\s+float\s+EFX_AL_AnamorphicSpriteMaskStrength\s*<([^>]*)>",
        lens,
        re.S,
    )
    check(
        texture_strength_decl is not None
        and 'ui_label = "Lens-Surface Texture Strength"' in texture_strength_decl.group(1)
        and "Ignored in Clean Optical Streak mode." in texture_strength_decl.group(1),
        "Lens-surface texture strength must be clearly scoped to the textured streak mode",
    )

    al_ambient_start = lens.find("float3 alFieldDebug = 0.0.xxx;")
    # The source has comments stripped, so use a code token rather than
    # the former section-heading comment as the end boundary.
    al_ambient_end = lens.find("float3 flareDebug = 0.0.xxx;", al_ambient_start)
    al_ambient_block = lens[al_ambient_start:al_ambient_end] if al_ambient_start >= 0 and al_ambient_end >= 0 else ""
    check(
        "high = min(0.0325f, high) * 1.15f;" in al_ambient_block
        and "threshDiff" not in al_ambient_block
        and "maxhigh" not in al_ambient_block,
        "Adaptive Lens ambient bright field must not retain unreachable 3.2 renormalization after its 0.0325 cap",
    )
    fog = strip_comments(sources.get("VolumetricFog", ""))
    dust = strip_comments(sources.get("VolumetricDust", ""))

    check(
        "fogColor = lerp(EFX_Luma(fogColor).xxx, fogColor, max(EFX_Fog_Saturation, 0.0));" in fog,
        "Fog saturation must pivot around the shared Rec.709 luminance function",
    )

    try:
        volumetric_core_source = (base / "Core" / "EchelonFX_VolumetricCore.fxh").read_text(encoding="utf-8")
        volumetric_core = strip_comments(volumetric_core_source)
    except OSError as exc:
        check(False, f"Shared volumetric lighting core unavailable: {exc}")
        volumetric_core = ""
    hg_start = volumetric_core.find("float EFX_VCore_HGLightResponse(")
    hg_body = braced_body(volumetric_core, hg_start) if hg_start >= 0 else ""
    check(
        "const float cosTheta = clamp(luma * 2.0 - 1.0, -1.0, 1.0);" in hg_body
        and "EFX_VCore_HGPhase(cosTheta, asymmetry)" in hg_body
        and "saturate(luma * 2.0 - 1.0)" not in hg_body,
        "Henyey-Greenstein luminance proxy must retain signed cosine values for backward scattering",
    )

    tint_start = volumetric_core.find("float3 EFX_VCore_ScatteringTint(")
    tint_body = braced_body(volumetric_core, tint_start) if tint_start >= 0 else ""
    check(
        "const float luminance = EFX_Luma(color);" in tint_body
        and "color - luminance.xxx + light.xxx" in tint_body,
        "Shared scattering tint must use the Rec.709 luminance pivot rather than the arithmetic RGB mean",
    )

    virtual_lights_source = (base / "Lighting" / "EchelonFX_VirtualLights.fx").read_text(encoding="utf-8")
    check(
        "luminance-preserving scattering tint" not in virtual_lights_source
        and virtual_lights_source.count("luminance-driven scattering tint") == 4,
        "Virtual Lights controls and color-chain documentation must describe the shared clamp-aware tint as luminance-driven",
    )
    virtual_lights = strip_comments(virtual_lights_source)
    check(
        "const float3 combinedEnv = EFX_VCore_AmbientColorLayered(uv, src.rgb, ambScale);" in fog
        and "const float3 envChroma = combinedEnv * rcp(max(envLuma, EFX_EPSILON));" in fog
        and "const float3 ambientFog = saturate(fogColor * envChroma * saturate(0.5 + envLuma));" in fog
        and "fogColor = lerp(fogColor, ambientFog, saturate(EFX_Fog_AmbientColorResponse));" in fog,
        "Fog ambient response must preserve the fog palette and apply the shared chroma/luminance modulation",
    )
    check(
        virtual_lights.count("EFX_VCore_AmbientColor(uv, src.rgb, 0.3 * (float)BUFFER_HEIGHT)") == 1
        and "envChroma = env * rcp(max(envLuma, EFX_EPSILON));" in virtual_lights
        and "const float3 ambientField = saturate(emission * envChroma * saturate(0.5 + envLuma));" in virtual_lights
        and "emission = lerp(emission, ambientField, saturate(ambientColorResponse));" in virtual_lights,
        "Virtual Lights must reuse one environment gather and modulate each light's own emission palette",
    )

    try:
        dust_core_source = (base / "Core" / "EchelonFX_VolumetricDustCore.fxh").read_text(encoding="utf-8")
        dust_core = strip_comments(dust_core_source)
    except OSError as exc:
        check(False, f"Dust color core unavailable: {exc}")
        dust_core = ""
    color_helper_start = dust_core.find("void EFX_VCore_ApplyColorPostProcess(")
    color_helper_body = braced_body(dust_core, color_helper_start) if color_helper_start >= 0 else ""
    check(
        "float3 ambientChroma, float ambientLuma" in dust_core[color_helper_start:color_helper_start + 420]
        and "const float3 ambientField = saturate(" in color_helper_body
        and "dustColor * ambientChroma * saturate(0.5 + ambientLuma)" in color_helper_body
        and "dustColor = lerp(dustColor, ambientField, saturate(ambientColorResponse));" in color_helper_body
        and "EFX_VCore_AmbientColor(" not in color_helper_body,
        "Dust ambient response must preserve the element palette with a caller-cached chroma/luminance estimate",
    )
    check(
        dust.count("EFX_VCore_AmbientColor(uv, src.rgb, 3.0)") == 1
        and "const float3 ambientEstimate = EFX_VCore_AmbientColor(uv, src.rgb, 3.0);" in dust
        and "dustAmbientLuma = EFX_Luma(ambientEstimate);" in dust
        and "dustAmbientChroma = ambientEstimate * rcp(max(dustAmbientLuma, EFX_EPSILON));" in dust
        and "anyAmbientColorResponse" in dust
        and "hazeColorActive" in dust and "moteColorActive" in dust
        and "const bool elementActive = isHaze ? hazeColorActive : moteColorActive;" in dust
        and "one cached 9-tap ambient estimate" in dust,
        "Dust must cache one normalized ambient estimate for active elements and accurately describe it in the UI",
    )
    step_start = dust_core.find("float EFX_VCore_StepTransmittance(")
    mid_start = dust_core.find("float EFX_VCore_MidTransmittance(")
    step_body = braced_body(dust_core, step_start) if step_start >= 0 else ""
    mid_body = braced_body(dust_core, mid_start) if mid_start >= 0 else ""
    check(
        "return exp(-max(sigmaT, 0.0) * stepLen);" in step_body
        and "return sqrt(max(transmittance * stepTransmittance, 0.0));" in mid_body
        and "EFX_EPSILON" not in mid_body,
        "Dust midpoint transmittance must preserve exact zero for complete extinction without a positive energy floor",
    )

    try:
        noise_source = (base / "Core" / "EchelonFX_VolumetricNoiseColor.fxh").read_text(encoding="utf-8")
        noise_code = strip_comments(noise_source)
    except OSError as exc:
        check(False, f"Volumetric noise/color core unavailable: {exc}")
        noise_code = ""
    ambient_start = noise_code.find("float3 EFX_VCore_AmbientColor(")
    ambient_body = braced_body(noise_code, ambient_start) if ambient_start >= 0 else ""
    check(
        "float3 sum = srcColor;" in ambient_body
        and "float w = 1.0;" in ambient_body
        and re.search(r"for\s*\(int i = 0; i < 8; (?:\+\+i|i\+\+)\)", ambient_body) is not None
        and "w += 1.0;" in ambient_body
        and "return sum * rcp(w);" in ambient_body,
        "Dust ambient color estimate must remain a center sample plus eight surrounding taps",
    )

    flare_blur_start = lens.find("float4 EFX_AL_GaussBlur22(")
    flare_blur_body = braced_body(lens, flare_blur_start) if flare_blur_start >= 0 else ""
    # The original 21-tap Gaussian is preserved by pairing adjacent samples:
    # one bilinear fetch at each pair's weighted centroid carries the sum of
    # the two source weights. Validate the coefficients instead of relying on
    # a fragile tap-count comment.
    reference_blur_weights = [
        0.082607, 0.080977, 0.076276, 0.069041, 0.060049, 0.050187,
        0.040306, 0.031105, 0.023066, 0.016436, 0.011254,
    ]
    expected_blur_offsets = [0.0]
    expected_blur_weights = [reference_blur_weights[0]]
    for pair_start in range(1, 11, 2):
        first_weight = reference_blur_weights[pair_start]
        second_weight = reference_blur_weights[pair_start + 1]
        pair_weight = first_weight + second_weight
        expected_blur_weights.append(pair_weight)
        expected_blur_offsets.append(
            (pair_start * first_weight + (pair_start + 1) * second_weight)
            / pair_weight
        )

    def float_array(body: str, name: str) -> list[float] | None:
        match = re.search(
            r"const\s+float\s+" + re.escape(name)
            + r"\[6\]\s*=\s*\{([^}]*)\}",
            body,
            re.S,
        )
        if match is None:
            return None
        return [
            float(value)
            for value in re.findall(
                r"[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?",
                match.group(1),
            )
        ]

    actual_blur_offsets = float_array(flare_blur_body, "blurOffsets")
    actual_blur_weights = float_array(flare_blur_body, "blurWeights")
    paired_kernel_matches = (
        actual_blur_offsets is not None
        and actual_blur_weights is not None
        and len(actual_blur_offsets) == len(expected_blur_offsets)
        and len(actual_blur_weights) == len(expected_blur_weights)
        and all(abs(a - b) <= 2.0e-6 for a, b in zip(actual_blur_offsets, expected_blur_offsets))
        and all(abs(a - b) <= 2.0e-6 for a, b in zip(actual_blur_weights, expected_blur_weights))
    )
    check(
        flare_blur_start >= 0
        and paired_kernel_matches
        and "for (int i = 1; i < 6; ++i)" in flare_blur_body
        and flare_blur_body.count("tex2Dlod(") == 3
        and "MinFilter = LINEAR; MagFilter = LINEAR;" in lens
        and "coord + offset" in flare_blur_body
        and "coord - offset" in flare_blur_body,
        "Adaptive Lens flare blur must preserve the 21-tap Gaussian with 11 linear-filtered reads per axis",
    )

    shaft_track_start = lens.find("void EFX_AL_ShaftTrackPS(")
    shaft_track_body = braced_body(lens, shaft_track_start) if shaft_track_start >= 0 else ""

    tracking_active_start = lens.find("bool EFX_AL_ShaftTrackingActive()")
    tracking_active_body = braced_body(lens, tracking_active_start) if tracking_active_start >= 0 else ""
    shaft_save_start = lens.find("void EFX_AL_ShaftSavePivotPS(")
    shaft_save_body = braced_body(lens, shaft_save_start) if shaft_save_start >= 0 else ""
    check(
        "EFX_AL_ShaftTrackingStrength > 0.0" in tracking_active_body
        and "EFX_AL_LightShaftIntensity > 0.0" in tracking_active_body
        and "EFX_AL_ShaftTrackingActive()" in shaft_save_body
        and "trusted ? tag : -tag" in shaft_save_body
        and "pivotData.w != 0.0" in shaft_save_body
        and "EFX_AL_ShaftPivotHistSampler" not in shaft_save_body
        and "storedPivot.w > 0.0 ? 1.0 : 0.0" in shaft_track_body
        and "abs(abs(storedPivot.w)" in shaft_track_body,
        "Adaptive Lens pivot history must sign its tag by position trust and save only while tracking is active",
    )
    check(
        "if (score > bestScore)" in shaft_track_body
        and "pivot = cellUV;" in shaft_track_body
        and "sourceDepth = cell.g;" in shaft_track_body
        and "EFX_LightShaft_TrackingPriorWeight(" in shaft_track_body
        and "EFX_LightShaft_SmoothPivot(" in shaft_track_body
        and "EFX_AL_ShaftPivotHistSampler" in shaft_track_body
        and "EFX_AL_ShaftTrackingActive()" in shaft_track_body
        and "EFX_Motion_" not in shaft_track_body
        and "historyMeta" not in shaft_track_body
        and "weightedPosition" not in shaft_track_body,
        "Adaptive Lens shaft pivot must use strongest coarse-cell selection and optional 1x1 smoothing without reprojected history",
    )

    check(
        "EFX_DOF_OverrideGrain && dofPresence > 0.0" in dof
        and "float depthRegion = 0.0;" in dof
        and "depthRegion = EFX_Kernel_DepthGateD(depth, depthState, 1.0);" in dof
        and "const bool ddPreview = (debugMode >= 11 && debugMode <= 13);" in dof
        and "const float ddScope = ddPreview ? 1.0 : (EFX_DOF_OverrideDD ? saturate(dofPresence * depthRegion) : 0.0);" in dof
        and "EFX_Kernel_DebandDitherScoped(" in dof
        and "float caGate = EFX_DOF_OverrideCA ?" in dof,
        "Depth of Field local Grain, CA and DD must follow both defocus presence and depth region",
    )
    check(
        "const float presence = (blendMode == 0) ? 1.0 : dofPresence;" in dof
        and "const float effectiveRegion = region;" in dof
        and "const float effectiveOpacity = opacity;" in dof
        and "const float grainPresence = (blendMode != 0) ? 1.0 : dofPresence;" in dof
        and not re.search(r"\bdepthScope\b", dof),
        "Depth of Field must not multiply partial presence into both region and opacity",
    )
    check(
        "const int caMode = EFX_DOF_OverrideCA ? clamp(EFX_DOF_CA, 0, 5) : 0;" in dof
        and "const float caStrength = EFX_DOF_OverrideCA ? saturate(EFX_DOF_CAStrength) : 0.0;" in dof
        and "const float caSpread = EFX_DOF_OverrideCA ? max(EFX_DOF_CASpread, 0.0) : 0.0;" in dof
        and "EFX_CA_Fringe(src.rgb, uv, caMode, dofCaStrength" in dof
        and "EFX_DOF_CA" in dof and "EFX_DOF_CAStrength" in dof,
        "Depth of Field local CA controls must be consumed and bypass when Override CA is off",
    )
    check(
        "const float defocusGate = saturate(cocGate * coverage * fieldBlur * saturate(EFX_DOF_Strength));" in dof
        and "depthRegion = EFX_Kernel_DepthGateD(depth, depthState, 1.0);" in dof
        and "const float fringeCompositeScale = depthRegion * ((blendMode == 0) ? defocusGate : 1.0);" in dof
        and "caSpread) * fringeCompositeScale;" in dof
        and "caSpread, EFX_DOF_CAStreakAxis) * fringeCompositeScale;" in dof
        and "if ((debugMode < 6 || debugMode > 10) && caGate > 0.0 && dofCaStrength > 0.0)" in dof
        and "fringeDelta = EFX_CA_Fringe(" in dof
        and "* caGate;" not in dof,
        "Depth of Field CA must apply defocus presence once across Normal and artistic blending",
    )
    check(
        "EFX_CompositeScoping(activeBlend, opacity, region, lensPresence" in lens
        and "if (EFX_AL_OverrideCA" in lens
        and "lensPresenceMask > 0.0 && region > 0.0" in lens
        and "caMode != 0 && caStrength > 0.0" in lens
        and "const float caPresenceScale = (blendMode != 0) ? 1.0 : lensPresenceMask;" in lens
        # The sprite CA delta subtracts the bare Ghost/Chapman texel it replaces
        # (flareBufferSample), never lensflareSample: that sum already carries the
        # sharp anamorphic core, which the FlareTex1-only displaced fetch does not.
        and "flareBufferSample = flareSample4.rgb;" in lens
        and "caSpread, flareBufferSample);" in lens
        and "rawRGB += (caDisplacedFlare - flareBufferSample) * caPresenceScale;" in lens
        and "rawRGB += (caDisplacedFlare - lensflareSample)" not in lens
        and "fringeDelta = linearDelta * caPresenceScale;" in lens
        and "fringeDelta = linearDelta * lensPresenceMask;" not in lens
        and "EFX_CompositeMasked(src, raw, activeBlend, effectiveOpacity, effectiveRegion, fringeDelta + grainDelta);" in lens
        and "EFX_Kernel_DebandDitherScoped(" in lens
        and "saturate(region * lensPresence)" in lens,
        "Adaptive Lens local CA must require active lens presence and depth region, then use the compositor's single presence scale",
    )
    check(
        re.search(r"if\s*\(\s*!EFX_AL_Enable\s*&&\s*debugMode\s*==\s*0\s*\)\s*return\s+src\s*;", lens) is not None,
        "Adaptive Lens master-off path must bypass local post-process overrides",
    )
    check(
        "(blendMode != 0) ? region * fogPresence : region" in fog
        and "EFX_Kernel_DebandDitherScoped(" in fog
        and "saturate(region * fogPresence)" in fog,
        "Volumetric Fog local post-processing must follow fog contribution",
    )
    check(
        "(blendMode != 0) ? region * dustPresence : region" in dust
        and "EFX_Kernel_DebandDitherScoped(" in dust
        and "saturate(region * dustPresence)" in dust,
        "Volumetric Dust local post-processing must follow dust contribution",
    )

    for name, source in (("VolumetricFog", fog), ("VolumetricDust", dust)):
        check(
            "motionPublished" in source
            and "EFX_Motion_IsValid(motion)" in source
            and "EFX_Motion_ReprojectionInFrame(uv, motion, previousUV)" in source,
            f"{name}: temporal reuse must validate Framework motion publication, vector and reprojection",
        )

    # USRR is a shared contract, not an independent per-effect quality switch:
    # the Framework owns the six settings and publishes them in control texels
    # 13-14; each volume owns only its persistent history.
    reservoir_path = base / "Core" / "EchelonFX_RadianceReservoir.fxh"
    try:
        reservoir_source = strip_comments(reservoir_path.read_text(encoding="utf-8"))
    except OSError as exc:
        check(False, f"USRR core unavailable: {exc}")
        reservoir_source = ""
    check(
        "float4 EFX_USRR_ResolveCandidates(" in reservoir_source
        and "float3 EFX_USRR_EstimateMode(" in reservoir_source
        and "float EFX_USRR_EncodeHistoryMeta(" in reservoir_source,
        "Fog and Dust must consume the shared USRR resolve, estimate and history contract",
    )

    for name, source, prefix, texture_prefix in (
        ("VolumetricFog", fog, "EFX_Fog_", "EchelonFX_Fog_"),
        ("VolumetricDust", dust, "EFX_Dust_", "EchelonFX_Dust_"),
    ):
        code = strip_comments(source)
        resolve_start = code.find(f"void {prefix}USRRResolvePS(")
        store_start = code.find(f"void {prefix}USRRStorePS(")
        resolve_body = braced_body(code, resolve_start) if resolve_start >= 0 else ""
        store_body = braced_body(code, store_start) if store_start >= 0 else ""

        check(
            '#include "../Core/EchelonFX_RadianceReservoir.fxh"' in source
            and "EFX_Kernel_Texel(13)" in code
            and "EFX_Kernel_Texel(14)" in code,
            f"{name}: must import USRR and consume Framework settings texels 13-14",
        )
        check(
            texture_pool_flag(source, f"{texture_prefix}USRR_History") is False
            and texture_pool_flag(source, f"{texture_prefix}USRR_HistoryMeta") is False,
            f"{name}: persistent USRR history and metadata must never be pooled",
        )
        # The layer wrapper already needs the source pixel to encode a signed
        # reservoir contribution. Pass that same value into the composite body
        # rather than fetching the identical back-buffer texel a second time.
        layer_start = code.find(f"float4 {prefix}USRRLayerPS(")
        layer_body = braced_body(code, layer_start) if layer_start >= 0 else ""
        composite_start = code.find(f"float4 {prefix}CompositeBody(")
        composite_body = braced_body(code, composite_start) if composite_start >= 0 else ""
        core_start = code.find(f"float4 {prefix}CompositeCore(")
        core_body = braced_body(code, core_start) if core_start >= 0 else ""
        usrr_composite_start = code.find(f"float4 {prefix}USRRCompositePS(")
        usrr_composite_body = (
            braced_body(code, usrr_composite_start)
            if usrr_composite_start >= 0 else ""
        )
        # The full-resolution layer owns exactly one source-color fetch.
        # Fog forwards it through CompositeBody -> CompositeCore, while Dust
        # forwards it directly to its sampler-free CompositeCore.
        composite_entrypoint_called = (
            f"{prefix}CompositeBody(" in layer_body
            or f"{prefix}CompositeCore(" in layer_body
        )
        check(
            composite_entrypoint_called
            and layer_body.count("EFX_SampleColor(uv)") == 1
            and "EFX_SampleColor(uv)" not in composite_body
            and "EFX_SampleColor(uv)" not in core_body,
            f"{name}: USRR layer must fetch source color once and pass it through the sampler-free composite path",
        )
        if prefix.rstrip("_") == "EFX_Dust":
            blend_resolver = core_body.find("const int   blendMode = EFX_Kernel_PickI(")
            resolved_mode_outputs = (
                "blendModeOut = blendMode;" in core_body
                and "debugModeOut = debugMode;" in core_body
                and "receiverDepth, hazeLayer, debugMode, blendMode, dustDepth, motionSample);" in layer_body
            )
        else:
            blend_resolver = layer_body.find("const int blendMode = EFX_Kernel_PickI(")
            resolved_mode_outputs = (
                f"{prefix}OverrideBlend" in layer_body
                and f"{prefix}Blend" in layer_body
            )
        reservoir_valid = layer_body.find("const float valid =")
        check(
            blend_resolver >= 0
            and reservoir_valid > layer_body.find(f"{prefix}CompositeCore(")
            and resolved_mode_outputs
            and "const bool localPostProcess = localGrainActive || localDDActive;" in layer_body
            and "debugMode == 0 && !localPostProcess && blendMode == 0" in layer_body,
            f"{name}: source-relative USRR contributions must bypass reuse for artistic blend modes and local grain/DD overrides",
        )
        local_postprocess_issues = usrr_local_postprocess_contract_issues(source, prefix)
        check(
            not local_postprocess_issues,
            f"{name}: USRR eligibility must ignore no-op local Grain/DD overrides: {local_postprocess_issues!r}",
        )
        check(
            "settings0.x > 0.5" in usrr_composite_body
            and "settings0.y > 0.0 || settings0.z > 0.0" in usrr_composite_body
            and usrr_composite_body.find("settings0.y > 0.0 || settings0.z > 0.0")
                < usrr_composite_body.find("EFX_USRR_ResolvedPoint"),
            f"{name}: USRR composite must bypass resolved/weight reads when reuse is disabled",
        )
        resolve_order = [
            resolve_body.find("const bool frameworkActive"),
            resolve_body.find("if (!frameworkActive)"),
            resolve_body.find("const float4 settings0 = EFX_Kernel_Texel(13)"),
            resolve_body.find("if (settings0.x <= 0.5)"),
            resolve_body.find("if (settings0.y <= 0.0 && settings0.z <= 0.0)"),
            resolve_body.find("const float4 current = tex2Dlod(EFX_USRR_CurrentPoint"),
            resolve_body.find("if (current.a <= 0.0)"),
            resolve_body.find("const float4 settings1 = EFX_Kernel_Texel(14)"),
            resolve_body.find("EFX_USRR_ResolveCandidates("),
        ]
        check(
            resolve_start >= 0 and all(position >= 0 for position in resolve_order)
            and resolve_order == sorted(resolve_order),
            f"{name}: USRR resolve must bypass disabled states before sampling contribution, depth or history",
        )
        check(
            "reservoirState = 0.0.xxxx;" in resolve_body
            and "if (settings0.y <= 0.0 && settings0.z <= 0.0)" in resolve_body,
            f"{name}: resolve must skip contribution reads when both reuse controls are zero",
        )
        motion_response_guard = (
            "if (settings0.y > 0.0 && EFX_Fog_CameraResponse > 0.0)"
            if name == "VolumetricFog"
            else "if (settings0.y > 0.0 && maxCameraResponse > 0.0)"
        )
        motion_guard = resolve_body.find(motion_response_guard)
        motion_guard_body = (
            braced_body(resolve_body, motion_guard)
            if motion_guard >= 0 else ""
        )
        motion_sample = resolve_body.find("motion = EFX_Motion_Sample(uv);")
        spatial_guard = resolve_body.find("if (settings0.z > 0.0)")
        spatial_guard_body = (
            braced_body(resolve_body, spatial_guard)
            if spatial_guard >= 0 else ""
        )
        check(
            motion_guard >= 0 and motion_sample > motion_guard
            and "motionPublished = EFX_Motion_Published(" in motion_guard_body
            and "[branch] if (motionPublished)" in motion_guard_body
            and "EFX_Motion_Sample(uv)" in motion_guard_body
            and spatial_guard > motion_sample
            and bool(spatial_guard_body)
            and "EFX_Motion_Published(" not in spatial_guard_body
            and "EFX_Motion_Sample(uv)" not in spatial_guard_body,
            f"{name}: temporal motion reads must be gated by temporal reuse and nonzero camera response; spatial-only reuse must remain motion-independent",
        )
        check(
            re.search(
                r"EFX_USRR_ResolveCandidates\([\s\S]*?settings0,\s*settings1,\s*false,\s*true,\s*weightSum\)",
                resolve_body,
            ) is not None,
            f"{name}: volumetric USRR must use depth-only validation and signed contribution mode",
        )
        store_order = [
            store_body.find("const bool frameworkActive"),
            store_body.find("const float4 settings0 = frameworkActive ? EFX_Kernel_Texel(13)"),
            store_body.find("if ("),
            store_body.find("const float4 current = tex2Dlod(EFX_USRR_CurrentPoint"),
            store_body.find("const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint"),
            store_body.find("const float depth = EFX_SampleDepth(uv)"),
        ]
        check(
            store_start >= 0 and all(position >= 0 for position in store_order)
            and store_order == sorted(store_order),
            f"{name}: history storage must reject disabled/empty reservoirs before dependent texture reads",
        )
        check(
            "settings0.y <= 0.0" in store_body
            and store_body.find("settings0.y <= 0.0") < store_body.find("EFX_USRR_CurrentPoint"),
            f"{name}: Store must invalidate history before texture reads when temporal reuse is disabled",
        )
        check(
            "EFX_USRR_EstimateMode(state, weight, true)" in code
            and "EFX_USRR_EncodeHistoryMeta(state.a)" in code,
            f"{name}: composite/store must preserve the signed estimate and represented mass contract",
        )

    check(
        '#include "../Core/EchelonFX_RadianceReservoir.fxh"' not in lens
        and "void EFX_AL_ShaftTemporalPS(" not in lens
        and "void EFX_AL_ShaftHistorySavePS(" not in lens
        and "EFX_AL_ShaftTemporalWeight" not in lens
        and "EFX_AL_ShaftTemporalDepthThreshold" not in lens
        and "EFX_AL_ShaftMotionConfidence" not in lens,
        "Adaptive Lens shaft rendering must remain current-frame only and must not allocate motion-reprojected shaft history",
    )

    for name, source, prefix, low, high in (
        ("VolumetricFog", fog, "EFX_Fog_", 10, 12),
        ("VolumetricDust", dust, "EFX_Dust_", 12, 14),
    ):
        check(
            f"ddNeeded = EFX_FWActive" in source
            and f"(!{prefix}OverrideDD && (debugMode >= {low} && debugMode <= {high}))" in source
            and f"clamp({prefix}DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;" in source
            and "|| ddLocalGlobalSampling);" in source
            and "ddNeeded ? EFX_Kernel_Texel(4)" in source
            and f"float4 EFX_FW5 = (ddNeeded && !{prefix}OverrideDD)" in source,
            f"{name}: global DD texels should load only for Framework diagnostic previews while keeping texel 4 reachable for the local override's Global sampling entry",
        )
        check(
            f"rtControlsNeeded = !{prefix}OverrideRT && EFX_FWActive" in source
            and f"frameworkFovNeeded = EFX_FWActive && {prefix}FOVSource == 0" in source
            and "float4 EFX_FW7RT = (rtControlsNeeded || frameworkFovNeeded)" in source
            and "float4 EFX_FW8RT = rtControlsNeeded ?" in source,
            f"{name}: RT texel 7 must remain available for Framework FOV independently of the local RT override; texel 8 remains override-gated",
        )
        check(
            f"asControlsNeeded = !{prefix}OverrideAS && EFX_FWActive" in source
            and "asControlsNeeded ? EFX_Kernel_Texel(6)" in source,
            f"{name}: AS global texel should not load when local override owns state",
        )

    check(
        # Single-exit composite: the bypasses share the one lazy DD state below
        # (no per-bypass on-demand DD resolver may return).
        "const bool bypass = strengthBypass || !depthState.usable;" in dof
        and "[branch] if (!bypass)" in dof
        and "float dofPresence = 0.0;" in dof
        and "float depthRegion = 0.0;" in dof
        and "ddGlobalPreview" not in dof
        and "EFX_FW4DD" not in dof
        and "EFX_CompositeMasked(src, src, blendMode, opacity, 0.0, 0.0.xxx)" not in dof
        and "clamp(EFX_DOF_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;" in dof
        and "ddNeeded = EFX_FWActive" in dof
        and "ddNeeded ? EFX_Kernel_Texel(4)" in dof
        and "float4 EFX_FW5 = (ddNeeded && !EFX_DOF_OverrideDD)" in dof,
        "Depth of Field global DD controls should load only for Framework previews while keeping texel 4 reachable for the local override's Global sampling entry",
    )
    check(
        "ddNeeded = EFX_FWActive" in lens
        and "clamp(EFX_AL_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;" in lens
        and "|| ddLocalGlobalSampling);" in lens
        and "ddNeeded ? EFX_Kernel_Texel(4)" in lens
        and "float4 EFX_FW5 = (ddNeeded && !EFX_AL_OverrideDD)" in lens,
        "Adaptive Lens global DD controls should load only for Framework previews while keeping texel 4 reachable for the local override's Global sampling entry",
    )
    check(
        "const bool ddPreview = (debugMode >= 11 && debugMode <= 13);" in lens
        and "const float ddScope = ddPreview ? 1.0 : (EFX_AL_OverrideDD ? saturate(region * lensPresence) : 0.0);" in lens,
        "Adaptive Lens local DD must be lens/depth scoped while its diagnostic views remain full-frame",
    )
    check(
        "const bool ddPreview = (debugMode >= 10 && debugMode <= 12);" in fog
        and "const float ddScope = ddPreview ? 1.0 : (EFX_Fog_OverrideDD ? saturate(region * fogPresence) : 0.0);" in fog,
        "Volumetric Fog local DD must be fog/depth scoped while its diagnostic views remain full-frame",
    )
    check(
        "const bool ddPreview = (debugMode >= 12 && debugMode <= 14);" in dust
        and "const float ddScope = ddPreview ? 1.0 : (EFX_Dust_OverrideDD ? saturate(region * dustPresence) : 0.0);" in dust,
        "Volumetric Dust local DD must be dust/depth scoped while its diagnostic views remain full-frame",
    )

    try:
        projection_source = strip_comments(
            (base / "Core" / "EchelonFX_CameraProjection.fxh").read_text(encoding="utf-8")
        )
        projection_start = projection_source.find("void EFX_CameraProjection_TangentPair(")
        projection_body = braced_body(projection_source, projection_start) if projection_start >= 0 else ""
        check(
            "const bool inheritFrameworkFov = frameworkActive && (fovSource == 0);" in projection_body
            and "const float cameraFov = clamp(" in projection_body
            and "inheritFrameworkFov ? frameworkFov : customFov, 30.0, 120.0);" in projection_body
            and "const float aspect = (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;" in projection_body
            and "tanV = tan(radians(cameraFov) * 0.5);" in projection_body
            and "tanH = tanV * aspect;" in projection_body
            and "if (!inheritFrameworkFov && fovAxis == 1)" in projection_body
            and "tanH = tan(radians(cameraFov) * 0.5);" in projection_body
            and "tanV = tanH * rcp(aspect);" in projection_body,
            "Shared camera projection must bound both FOV sources and preserve Framework vertical/custom-axis projection",
        )
        for name, source, wrapper, prefix in (
            ("Volumetric Fog", fog, "EFX_Fog_CameraTangentPair", "EFX_Fog_"),
            ("Volumetric Dust", dust, "EFX_Dust_CameraTangentPair", "EFX_Dust_"),
        ):
            wrapper_start = source.find(f"void {wrapper}(")
            wrapper_body = braced_body(source, wrapper_start) if wrapper_start >= 0 else ""
            check(
                '#include "../Core/EchelonFX_CameraProjection.fxh"' in source
                and "EFX_CameraProjection_TangentPair(" in wrapper_body
                and f"{prefix}FOVSource" in wrapper_body
                and f"{prefix}FieldOfView" in wrapper_body
                and f"{prefix}FieldOfViewAxis" in wrapper_body
                and "EFX_RT_TangentPair(" not in wrapper_body,
                f"{name} must route its Framework/custom camera projection through the shared resolver",
            )
        virtual_lights_source = (base / "Lighting" / "EchelonFX_VirtualLights.fx").read_text(encoding="utf-8")
        virtual_lights_code = strip_comments(virtual_lights_source)
        vl_start = virtual_lights_code.find("void EFX_VL_CameraTangentPair(")
        vl_body = braced_body(virtual_lights_code, vl_start) if vl_start >= 0 else ""
        check(
            "EFX_CameraProjection_TangentPair(" in vl_body
            and "EFX_VL_FOVSource" in vl_body
            and "EFX_VL_FieldOfView" in vl_body
            and "EFX_VL_FieldOfViewAxis" in vl_body,
            "Virtual Lights must remain on the same shared camera projection contract as Fog and Dust",
        )
    except OSError as exc:
        check(False, f"Shared camera projection dependency unavailable: {exc}")

    try:
        framework_source = (base / "Core" / "EchelonFX_Framework.fx").read_text(encoding="utf-8")
        framework_pass_names = technique_passes(framework_source, "EchelonFX_Framework")
        check(
            len(framework_pass_names) >= 2
            and framework_pass_names[-2:] == ["FilmGrain", "DebandDither"],
            "Framework must apply full-screen Film Grain before its final full-screen Debanding/Dithering pass",
        )
        framework_code = re.sub(r"\s+", " ", strip_comments(framework_source))
        check(
            re.search(
                r"else if \(slot == 13\) outColor = float4\(EFX_Framework_USRREnable \? 1\.0 : 0\.0, EFX_Framework_USRRTemporalReuse, EFX_Framework_USRRSpatialReuse, EFX_Framework_USRRRadius\);",
                framework_code,
            ) is not None
            and re.search(
                r"else outColor = float4\(EFX_Framework_USRRDepthThreshold, EFX_Framework_USRRMotionConfidence, 0\.0, 0\.0\);",
                framework_code,
            ) is not None,
            "Framework USRR controls must remain published in stable texels 13-14",
        )
        check(
            "Volumetric Fog" in framework_source and "Volumetric Dust" in framework_source,
            "Framework USRR documentation must list the Fog and Dust consumers",
        )
        check(
            'ui_label = "Relative Depth Threshold"' in framework_source
            and "Surface effects may add normal validation" in framework_source
            and "volumetric" in framework_source.lower()
            and "Fog and Dust use depth and motion validation only" in framework_source,
            "Framework USRR depth tooltip must distinguish surface from volumetric validation",
        )
    except OSError as exc:
        check(False, f"Framework dependency unavailable: {exc}")

    try:
        fog_core = (base / "Core" / "EchelonFX_VolumetricFogCore.fxh").read_text(encoding="utf-8")
        check("SUPERSEDED:" not in fog_core and "integration.ture-integrated" not in fog_core,
              "Fog Core contains obsolete malformed subsystem prose")
    except OSError as exc:
        check(False, f"Fog Core dependency unavailable: {exc}")

    for dependency in DEPENDENCIES:
        check((base / dependency).is_file(), f"missing Cinematic dependency: {dependency}")

    if findings:
        print(f"Cinematic audit: FAIL ({checks} checks, {len(findings)} findings)")
        for finding in findings:
            print(f"  - {finding}")
        return 1, findings
    print(f"Cinematic audit: PASS ({checks} source/UI/resource contracts)")
    return 0, []


def camera_tangent_pair_reference(
    framework_active: bool,
    framework_fov: float,
    fov_source: int,
    custom_fov: float,
    fov_axis: int,
    width: int,
    height: int,
) -> tuple[float, float]:
    """CPU reference for the shared aspect-correct, range-bounded FOV resolver."""
    inherit_framework = framework_active and fov_source == 0
    requested_fov = framework_fov if inherit_framework else custom_fov
    camera_fov = min(max(float(requested_fov), 30.0), 120.0)
    aspect = float(width) / float(height)
    tan_v = math.tan(math.radians(camera_fov) * 0.5)
    tan_h = tan_v * aspect
    if not inherit_framework and fov_axis == 1:
        tan_h = math.tan(math.radians(camera_fov) * 0.5)
        tan_v = tan_h / aspect
    return tan_v, tan_h


def self_test() -> int:
    """Exercise parsing helpers independently of shader source files."""
    example = r'''
        // Fake technique/pass names in comments must be ignored.
        technique Test < ui_tooltip = "test"; > {
            pass First { PixelShader = PS(); }
            pass Second { PixelShader = PS(); }
        }
        uniform float Hidden < source = "timer"; hidden = true; >;
        uniform int Mode < ui_items = "One\0" "Two\0"; ui_label = "Mode"; > = 0;
        texture2D Scratch < pooled = true; > { Width = 8; Height = 8; Format = RGBA16F; };
        texture2D History < pooled = false; > { Width = 8; Height = 8; Format = RGBA16F; };
        int Stable() { switch (x) { case 0: return 4; case 1: return 3; } return 0; }
    '''
    # Projection checks cover Framework precedence, custom axis conversion,
    # and invalid hand-edited values at both ends of the supported FOV range.
    framework_v, framework_h = camera_tangent_pair_reference(
        True, 75.0, 0, 110.0, 1, 1920, 1080)
    expected_framework_v = math.tan(math.radians(37.5))
    if abs(framework_v - expected_framework_v) > 1.0e-12 or abs(
        framework_h - expected_framework_v * (1920.0 / 1080.0)
    ) > 1.0e-12:
        print("self-test failed: Framework FOV must remain vertical and ignore the local axis", file=sys.stderr)
        return 1

    custom_vertical = camera_tangent_pair_reference(
        False, 75.0, 1, 75.0, 0, 1920, 1080)
    if abs(custom_vertical[0] - expected_framework_v) > 1.0e-12:
        print("self-test failed: custom vertical FOV", file=sys.stderr)
        return 1

    custom_horizontal = camera_tangent_pair_reference(
        False, 75.0, 1, 90.0, 1, 1920, 1080)
    aspect = 1920.0 / 1080.0
    if abs(custom_horizontal[1] - 1.0) > 1.0e-12 or abs(
        custom_horizontal[0] - 1.0 / aspect
    ) > 1.0e-12:
        print("self-test failed: custom horizontal FOV aspect conversion", file=sys.stderr)
        return 1

    clamped_low = camera_tangent_pair_reference(
        False, 75.0, 1, -100.0, 0, 1920, 1080)
    clamped_high = camera_tangent_pair_reference(
        False, 75.0, 1, 180.0, 1, 1920, 1080)
    framework_clamped = camera_tangent_pair_reference(
        True, 180.0, 0, 75.0, 0, 1920, 1080)
    if not all(math.isfinite(value) for pair in (
        clamped_low, clamped_high, framework_clamped) for value in pair):
        print("self-test failed: FOV clamp must keep projection finite", file=sys.stderr)
        return 1
    if abs(clamped_low[0] - math.tan(math.radians(15.0))) > 1.0e-12:
        print("self-test failed: lower FOV clamp", file=sys.stderr)
        return 1
    if abs(clamped_high[1] - math.tan(math.radians(60.0))) > 1.0e-12:
        print("self-test failed: upper custom FOV clamp", file=sys.stderr)
        return 1
    if abs(framework_clamped[0] - math.tan(math.radians(60.0))) > 1.0e-12:
        print("self-test failed: upper Framework FOV clamp", file=sys.stderr)
        return 1

    if technique_passes(example, "Test") != ["First", "Second"]:
        print("self-test failed: technique parsing", file=sys.stderr)
        return 1
    if comment_hygiene_issues("// stale X3511 compiler note\n// malformed note  // duplicate marker") != [1, 2]:
        print("self-test failed: comment hygiene detection", file=sys.stderr)
        return 1
    if comment_hygiene_issues("// bounded loops limit code expansion.") != []:
        print("self-test failed: comment hygiene false positive", file=sys.stderr)
        return 1
    branch_sample = """#if EFX_API_D3D9
        [flatten]
#else
        [branch]
#endif
        if (FEATURE_ENABLE)
        {
            value = Evaluate();
        }"""
    if not renderer_specialized_branch(branch_sample, "FEATURE_ENABLE"):
        print("self-test failed: renderer-specialized uniform branch contract", file=sys.stderr)
        return 1
    if renderer_specialized_branch(branch_sample.replace("[branch]", "[flatten]"), "FEATURE_ENABLE"):
        print("self-test failed: renderer-specialized branch must reject flattened modern path", file=sys.stderr)
        return 1
    uniforms = parse_uniforms(example)
    if set(uniforms) != {"Mode"}:
        print("self-test failed: hidden uniform boundary", file=sys.stderr)
        return 1
    if selector_items(uniforms["Mode"][0]) != ["One", "Two"]:
        print("self-test failed: combo parsing", file=sys.stderr)
        return 1
    if metadata_number("ui_min = -0.85; ui_step = 0.01;", "ui_min") != -0.85:
        print("self-test failed: numeric metadata parsing", file=sys.stderr)
        return 1
    if stable_mapping(example, "Stable") != {0: 4, 1: 3}:
        print("self-test failed: stable enum mapping", file=sys.stderr)
        return 1
    if texture_pool_flag(example, "Scratch") is not True:
        print("self-test failed: pooled scratch parser", file=sys.stderr)
        return 1
    if texture_pool_flag(example, "History") is not False:
        print("self-test failed: unpooled history parser", file=sys.stderr)
        return 1
    descriptors = texture_descriptors(example)
    if descriptors.get("Scratch") != {"format": "RGBA16F", "pooled": True}:
        print("self-test failed: texture descriptor parser", file=sys.stderr)
        return 1

    blue_noise_sample = r"""
        uniform bool EFX_TEST_BlueNoise < ui_category = "Test"; ui_label = "Blue Noise"; ui_tooltip = "Stable blue noise."; > = false;
        float Phase(float2 pixel) {
            float phase = EFX_Deband_Hash12(pixel);
            [branch] if (EFX_TEST_BlueNoise)
                phase = EFX_RT_JitterEx(pixel, false, 1);
            return phase;
        }
    """
    blue_noise_uniforms = parse_uniforms(blue_noise_sample)
    if blue_noise_uniforms.get("EFX_TEST_BlueNoise", (None, None))[1] != "false" or (
        "float phase = EFX_Deband_Hash12(pixel);" not in blue_noise_sample
        or "[branch] if (EFX_TEST_BlueNoise)" not in blue_noise_sample
        or "EFX_RT_JitterEx(pixel, false, 1)" not in blue_noise_sample
    ):
        print("self-test failed: blue-noise opt-in must retain a stable legacy default path", file=sys.stderr)
        return 1

    kernel_texel_sample = r"""
        void NoDepthPS() {
            float4 fw0 = EFX_Kernel_Texel(0);
            float4 fw2 = EFX_Kernel_Texel(2);
        }
        void DepthPS() {
            float4 fw0 = EFX_Kernel_Texel(0);
            float4 fw1 = EFX_Kernel_Texel(1);
            float4 fw2 = EFX_Kernel_Texel(2);
        }
    """
    if kernel_texel1_read_contract_issues(kernel_texel_sample, ("NoDepthPS",)):
        print("self-test failed: depth-free shader must not fetch Framework texel 1", file=sys.stderr)
        return 1
    if not kernel_texel1_read_contract_issues(kernel_texel_sample, ("DepthPS",)):
        print("self-test failed: depth-gated shader may fetch Framework texel 1", file=sys.stderr)
        return 1

    ambient_dirt_sample = r"""
        texture EFX_AL_AlInTex < pooled = true; > {
            Width = BUFFER_WIDTH / 16; Height = BUFFER_HEIGHT / 16; Format = RGBA32F;
        };
        texture EFX_AL_AlOutTex < pooled = true; > {
            Width = BUFFER_WIDTH / 16; Height = BUFFER_HEIGHT / 16; Format = RGBA32F;
        };
        #define EFX_AL_AL_TEXEL float2(1.0 / max((float)(BUFFER_WIDTH / 16), 1.0), 1.0 / max((float)(BUFFER_HEIGHT / 16), 1.0))
    """
    if ambient_dirt_texel_contract_issues(ambient_dirt_sample):
        print("self-test failed: ambient-dirt texel dimensions", file=sys.stderr)
        return 1
    mismatched_ambient_dirt = ambient_dirt_sample.replace(
        "BUFFER_HEIGHT / 16), 1.0)", "BUFFER_HEIGHT / 16.0), 1.0)"
    )
    if not ambient_dirt_texel_contract_issues(mismatched_ambient_dirt):
        print("self-test failed: ambient-dirt fractional-dimension regression", file=sys.stderr)
        return 1

    usrr_local_sample = r"""
        float4 EFX_TEST_USRRLayerPS() {
            const bool localGrainActive = EFX_TEST_OverrideGrain && EFX_TEST_Grain > 0 && EFX_TEST_GrainAmount > 0.0;
            const bool localDDActive = EFX_TEST_OverrideDD && ((EFX_TEST_DebandMode > 0 && EFX_TEST_DebandStrength > 0.0) || (EFX_TEST_DitherMode > 0 && EFX_TEST_DitherStrength > 0.0));
            const bool localPostProcess = localGrainActive || localDDActive;
        }
    """
    if usrr_local_postprocess_contract_issues(usrr_local_sample, "EFX_TEST"):
        print("self-test failed: no-op-aware USRR local post-process contract", file=sys.stderr)
        return 1
    toggle_only_usrr_sample = usrr_local_sample.replace(
        "const bool localPostProcess = localGrainActive || localDDActive;",
        "const bool localPostProcess = EFX_TEST_OverrideGrain || EFX_TEST_OverrideDD;",
        1,
    )
    if not usrr_local_postprocess_contract_issues(toggle_only_usrr_sample, "EFX_TEST"):
        print("self-test failed: toggle-only USRR invalidation regression", file=sys.stderr)
        return 1

    # Fog Height is a screen-space opacity fade, not a camera/volume transform.
    # Verify its neutral default, top-clear orientation, smooth transition and
    # stable full-opacity region below the selected fade extent.
    if any(fog_height_mask_reference(0.0, y) != 1.0 for y in (0.0, 0.25, 0.5, 1.0)):
        print("self-test failed: Fog Height zero must preserve the full fog", file=sys.stderr)
        return 1
    if fog_height_mask_reference(0.5, 0.0) != 0.0:
        print("self-test failed: Fog Height must clear the top edge", file=sys.stderr)
        return 1
    if not 0.0 < fog_height_mask_reference(0.5, 0.25) < 1.0:
        print("self-test failed: Fog Height transition must be smooth", file=sys.stderr)
        return 1
    if fog_height_mask_reference(0.5, 0.5) != 1.0 or fog_height_mask_reference(0.5, 0.75) != 1.0:
        print("self-test failed: Fog Height must restore full fog below its fade boundary", file=sys.stderr)
        return 1
    if not fog_height_mask_reference(1.0, 0.25) < fog_height_mask_reference(1.0, 0.75):
        print("self-test failed: Fog Height must increase monotonically from top to bottom", file=sys.stderr)
        return 1
    if not fog_height_mask_reference(0.5, 0.25, 0.1) < fog_height_mask_reference(0.5, 0.25, -0.1):
        print("self-test failed: Fog Height boundary noise must move the fade extent coherently", file=sys.stderr)
        return 1

    # Humidity is an additive density floor, so zero base density remains
    # active when humidity is nonzero; the all-zero state stays neutral.
    if fog_density_reference(0.0, 0.0) != 0.0:
        print("self-test failed: zero Fog Density and Humidity must remain neutral", file=sys.stderr)
        return 1
    if abs(fog_density_reference(0.0, 1.0) - 0.1) > 1.0e-12:
        print("self-test failed: Fog Humidity must contribute its baseline floor at zero density", file=sys.stderr)
        return 1
    if fog_density_reference(1.25, 0.0) != 1.25:
        print("self-test failed: zero Fog Humidity must preserve the base density", file=sys.stderr)
        return 1
    if abs(fog_density_reference(-0.5, 1.0) - 0.1) > 1.0e-12:
        print("self-test failed: clamped negative base density must still allow the humidity floor", file=sys.stderr)
        return 1

    print("Cinematic audit self-test: PASS")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    # --root matches the Lighting audit and every other Harness CLI. Keep
    # the old positional root as a compatibility alias for existing local tools.
    parser.add_argument("legacy_root", nargs="?", type=Path, default=None,
                        help=argparse.SUPPRESS)
    parser.add_argument("--root", type=Path, default=None,
                        help="codebase root containing Shaders/ and qa/plugins/tools/reshade-shader-harness/")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args(argv)
    if args.root is not None and args.legacy_root is not None:
        parser.error("specify the codebase root once, using --root")
    root = args.root or args.legacy_root or ROOT
    return self_test() if args.self_test else run_audit(root.resolve())[0]


if __name__ == "__main__":
    raise SystemExit(main())
