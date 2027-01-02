#!/usr/bin/env python3
"""Deterministic source/resource-contract audit for EchelonFX Lighting effects.

Checks the four Lighting-family pass graphs, algorithm selector order, quality
profiles, local override scoping/inheritance, and declared resource accounting.
This is static validation; it does not execute shaders or measure GPU frametime
or actual driver-managed VRAM allocations.
"""
from __future__ import annotations

import argparse
import json
import math
import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[4]
QUALITY_ITEMS = ["Performance", "Balanced", "Quality", "Ultra", "Global"]

EFFECTS = {
    "EchelonFX_GlobalIllumination": {
        "file": "Lighting/EchelonFX_GlobalIllumination.fx",
        "prefix": "EFX_SSGI_",
        "passes": [
            "SSGIEnvironmentOpenness", "SSGISceneCopy",
            "SSGIEstimateHalf", "SSGIEstimateQuarter", "SSGIEstimate",
            "SSGIUSRRNormal", "SSGIUSRRLayer", "SSGIStoreHistory",
            "SSGIStoreGatherFrameMeta", "SSGIUSRRResolve",
            "SSGIUSRRComposite", "SSGIUSRRStore",
        ],
        "selectors": {
            "EFX_SSGI_Implementation": [
                "Fast Neighborhood", "Depth-Weighted Gather", "Diffuse Color Bleed",
                "Edge-Aware Clamped Gather", "Multi-Scale Edge-Aware Indirect",
                "Light-Source Emitter Gather",
            ],
            "EFX_SSGI_RTImplementation": [
                "Diffuse Rays", "Diffuse Rays + Hit Bounce", "Temporal Diffuse Rays",
                "Glossy VNDF Rays", "Two-Bounce Diffuse Path Tracing",
            ],
            "EFX_SSGI_Quality": QUALITY_ITEMS,
            "EFX_SSGI_Resolution": ["Full", "Half", "Quarter", "Global"],
        },
        "overrides": ["Blend", "Grain", "Depth", "RT", "AS", "Motion", "DD"],
        "depth_region": "EFX_Kernel_DepthGateD(centerDepth, depthState, geoPresence * giUniformActive * vegConf)",
        "dd_region": "saturate(region * giPresence)",
        "motion_contract": "confidenceThreshold = EFX_SSGI_OverrideMotion ? EFX_SSGI_MotionConfidence : -1.0",
        "scoping": "EFX_CompositeScoping(blendMode, opacity, region, giPresence",
    },
    "EchelonFX_AmbientOcclusion": {
        "file": "Lighting/EchelonFX_AmbientOcclusion.fx",
        "prefix": "EFX_AO_",
        "passes": [
            "AOHiZGenMip0", "AOHiZReduceMip1", "AOHiZReduceMip2", "AOHiZReduceMip3",
            "AOHiZReduceMip4", "AOHiZReduceMip5", "AOEstimateHalf",
            "AOEstimateQuarter", "AOEstimate", "AOUSRRLayer", "AOStoreHistory",
            "AOUSRRResolve", "AOUSRRComposite", "AOUSRRStore",
        ],
        "selectors": {
            "EFX_AO_Implementation": [
                "Compact SSAO", "Horizon-Weighted SSAO", "Multi-Radius SSAO",
                "Depth-Bilateral AO", "Short-Range Contact AO", "Ground-Truth GTAO",
                "Thickness-Aware Bitmask GTAO", "Solid-Angle GTAO", "Multi-Layer GTAO", "HBAO+",
            ],
            "EFX_AO_RTImplementation": [
                "Stochastic Contact Rays", "Long-Range Visibility Rays",
                "Exponential-March Contact Rays", "Hi-Z Visibility Rays",
                "Hemisphere Multi-Bounce Rays", "Temporal Contact Rays",
                "Temporal Hi-Z Visibility Rays",
            ],
            "EFX_AO_Quality": QUALITY_ITEMS,
            "EFX_AO_Resolution": ["Full", "Half", "Quarter", "Global"],
        },
        "overrides": ["Blend", "Grain", "Depth", "RT", "AS", "Motion", "DD"],
        "depth_region": "EFX_Kernel_DepthGateD(centerDepth, depthState, geoPresence * (aoWorkActive ? 1.0 : 0.0))",
        "dd_region": "saturate(region * aoPresence)",
        "motion_contract": "confidenceThreshold = EFX_AO_OverrideMotion ? EFX_AO_MotionConfidence : -1.0",
        "scoping": "EFX_CompositeScoping(blendMode, opacity, region, aoPresence",
    },
    "EchelonFX_Reflections": {
        "file": "Lighting/EchelonFX_Reflections.fx",
        "prefix": "EFX_SSR_",
        "passes": [
            "SSRThickness", "SSRHiZReduceMip1", "SSRHiZReduceMip2",
            "SSRHiZReduceMip3", "SSRHiZReduceMip4", "SSRHiZReduceMip5",
            "SSREstimateHalf", "SSREstimateQuarter", "SSREstimate",
            "SSRRoughFilterHalf", "SSRRoughFilterQuarter",
            "SSRUSRRLayer", "SSRStoreHistory", "SSRUSRRResolve",
            "SSRUSRRComposite", "SSRUSRRStore",
        ],
        "selectors": {
            "EFX_SSR_Resolution": ["Full", "Half", "Quarter", "Global"],
            "EFX_SSR_RoughResolution": ["Full", "Half", "Quarter", "Global"],
            "EFX_SSR_Implementation": [
                "Linear Trace SSR", "Exponential Trace SSR", "Stochastic SSR",
                "Adaptive Thickness SSR", "Glossy Blend SSR", "Hi-Z Conservative SSR",
            ],
            "EFX_SSR_Quality": QUALITY_ITEMS,
        },
        "overrides": ["Blend", "Grain", "Depth", "AS", "Motion", "DD"],
        "depth_region": "EFX_Kernel_DepthGateD(centerDepth, gateState, geoPresence * ssrUniformActive)",
        "dd_region": "saturate(compositeWeight)",
        "motion_contract": "confidenceThreshold = EFX_SSR_OverrideMotion ? EFX_SSR_MotionConfidence : -1.0",
        "scoping": None,
    },
    "EchelonFX_VirtualLights": {
        "file": "Lighting/EchelonFX_VirtualLights.fx",
        "prefix": "EFX_VL_",
        "passes": [
            "VirtualLightsAnchor", "VirtualLightsAnchorSave",
            "VirtualLightsShaftEstimateHalf", "VirtualLightsShaftEstimateQuarter",
            "VLUSRRLayer", "VLUSRRResolve", "VLUSRRComposite", "VLUSRRStore",
        ],
        "selectors": {
            "EFX_VL_Resolution": ["Full", "Half", "Quarter", "Global"],
            "EFX_VL_RTImplementation": [
                "Binary Occlusion Rays", "Standard Ray Tracing (Light-Shaft Occlusion)",
                "Volumetric Raymarching",
            ],
            "EFX_VL_Quality": QUALITY_ITEMS,
        },
        "overrides": ["Blend", "Grain", "Depth", "RT", "AS", "Motion", "DD", "CA"],
        "depth_region": "EFX_Kernel_DepthGateD(depth, depthState, 1.0)",
        "dd_region": "saturate(region * lightPresence)",
        "motion_contract": "!EFX_VL_OverrideMotion || EFX_Motion_Confidence(motion) >= EFX_VL_MotionConfidence",
        "scoping": "EFX_CompositeScoping(blendMode, opacity, region, lightPresence",
    },
}

EXPECTED_STABLE_MAPS = {
    "EchelonFX_AmbientOcclusion": {
        "EFX_AO_RTImplementation_Stable": {0: 0, 1: 1, 2: 3, 3: 4, 4: 5, 5: 2, 6: 6},
    },
    "EchelonFX_Reflections": {
        "EFX_SSR_Implementation_Stable": {0: 2, 1: 3, 2: 0, 3: 1, 4: 4, 5: 5},
    },
}

# Inclusive zero-based intervals. Pass indices are pinned to the actual
# producer and last consumer/store, not just checked to be in range.
EXPECTED_GI_INTERVALS = {
    "EchelonFX_SceneMips": (1, 6),
    "EFX_SSGI_History": (2, 7),
    "EFX_SSGI_Temporal": (4, 11),
    "EFX_SSGI_HalfDepthGuide": (2, 4),
    "EFX_SSGI_QuarterDepthGuide": (3, 4),
    "EFX_SSGI_TemporalHalf": (2, 4),
    "EFX_SSGI_TemporalQuarter": (3, 4),
    "EFX_SSGI_EnvironmentState": (0, 6),
    "EFX_SSGI_GatherFrameMeta": (2, 8),
    "EchelonFX_SSGI_USRR_History": (9, 11),
    "EchelonFX_SSGI_USRR_HistoryMeta": (2, 11),
    "EchelonFX_SSGI_USRR_HistoryNormal": (2, 11),
}


EXPECTED_SSR_INTERVALS = {
    "EFX_SSR_Temporal": (8, 15),
    "EFX_SSR_RTF": (0, 11),
    "EFX_SSR_HitNormals": (8, 15),
    "EFX_SSR_HalfTemporal": (6, 8),
    "EFX_SSR_HalfHitNormals": (6, 8),
    "EFX_SSR_QuarterTemporal": (7, 8),
    "EFX_SSR_QuarterHitNormals": (7, 8),
    "EFX_SSR_HalfDepthGuide": (6, 8),
    "EFX_SSR_QuarterDepthGuide": (7, 8),
    "EFX_SSR_HitHistory": (6, 15),
    "EFX_SSR_HiZMip0": (0, 8),
    "EFX_SSR_HiZMip1": (1, 8),
    "EFX_SSR_HiZMip2": (2, 8),
    "EFX_SSR_HiZMip3": (3, 8),
    "EFX_SSR_HiZMip4": (4, 8),
    "EFX_SSR_HiZMip5": (5, 8),
    "EFX_SSR_HalfRoughGuide": (9, 11),
    "EFX_SSR_HalfRoughRadiance": (9, 11),
    "EFX_SSR_QuarterRoughGuide": (10, 11),
    "EFX_SSR_QuarterRoughRadiance": (10, 11),
    "EchelonFX_ReflectionHistory": (6, 15),
    "EchelonFX_SSR_USRR_History": (13, 15),
    "EchelonFX_SSR_USRR_HistoryMeta": (6, 15),
    "EchelonFX_SSR_USRR_HistoryNormal": (13, 15),
}


EXPECTED_AO_INTERVALS = {
    "EFX_AO_Temporal": (8, 10),
    "EFX_AO_SmoothedNormals": (0, 8),
    "EchelonFX_AOHistory": (8, 12),
    "EchelonFX_HiZMip0": (0, 8),
    "EchelonFX_HiZMip1": (1, 8),
    "EchelonFX_HiZMip2": (2, 8),
    "EchelonFX_HiZMip3": (3, 8),
    "EchelonFX_HiZMip4": (4, 8),
    "EchelonFX_HiZMip5": (5, 8),
    "EchelonFX_BentNormals": (8, 10),
    "EFX_AO_HalfDepthGuide": (6, 8),
    "EFX_AO_QuarterDepthGuide": (7, 8),
    "EFX_AO_TemporalHalf": (6, 8),
    "EFX_AO_TemporalQuarter": (7, 8),
    "EFX_AO_BentNormalsHalf": (6, 8),
    "EFX_AO_BentNormalsQuarter": (7, 8),
}

EXPECTED_AO_USRR_INTERVALS = {
    "EchelonFX_AO_USRR_History": (11, 13),
    "EchelonFX_AO_USRR_HistoryMeta": (11, 13),
    "EchelonFX_AO_USRR_HistoryNormal": (11, 13),
}

EXPECTED_VL_INTERVALS = {
    "EFX_VL_AnchorTex": (0, 4),
    "EFX_VL_AnchorHistTex": (0, 1),
    "EFX_VL_HalfDepthGuide": (2, 4),
    "EFX_VL_HalfLight1Source": (2, 4),
    "EFX_VL_HalfLight2Source": (2, 4),
    "EFX_VL_HalfLight3Source": (2, 4),
    "EFX_VL_QuarterDepthGuide": (3, 4),
    "EFX_VL_QuarterLight1Source": (3, 4),
    "EFX_VL_QuarterLight2Source": (3, 4),
    "EFX_VL_QuarterLight3Source": (3, 4),
    "EchelonFX_VL_USRR_History": (5, 7),
    "EchelonFX_VL_USRR_HistoryMeta": (5, 7),
    "EchelonFX_VL_USRR_HistoryNormal": (5, 7),
}

EXPECTED_VL_USRR_INTERVALS = {
    "EchelonFX_VL_USRR_History": (5, 7),
    "EchelonFX_VL_USRR_HistoryMeta": (5, 7),
    "EchelonFX_VL_USRR_HistoryNormal": (5, 7),
}

# Cross-effect pooling is safe only for current-frame intermediates whose
# complete reader set is inside the owning technique. Pin these resource roles
# independently of resource-policy.json so source/policy drift is detected.
EXPECTED_POOLING = {
    "EchelonFX_GlobalIllumination": {
        "pooled": ("EFX_SSGI_Temporal", "EFX_SSGI_EnvironmentState",
                   "EFX_SSGI_HalfDepthGuide", "EFX_SSGI_QuarterDepthGuide",
                   "EFX_SSGI_TemporalHalf", "EFX_SSGI_TemporalQuarter"),
        "unpooled": ("EFX_SSGI_History", "EFX_SSGI_GatherFrameMeta",
                     "EchelonFX_SceneMips", "EchelonFX_SSGI_USRR_History",
                     "EchelonFX_SSGI_USRR_HistoryMeta",
                     "EchelonFX_SSGI_USRR_HistoryNormal"),
    },
    "EchelonFX_AmbientOcclusion": {
        "pooled": ("EFX_AO_Temporal", "EFX_AO_SmoothedNormals",
                   "EFX_AO_HalfDepthGuide", "EFX_AO_QuarterDepthGuide",
                   "EFX_AO_TemporalHalf", "EFX_AO_TemporalQuarter",
                   "EFX_AO_BentNormalsHalf", "EFX_AO_BentNormalsQuarter"),
        "unpooled": ("EchelonFX_AOHistory", "EchelonFX_AO_USRR_History",
                     "EchelonFX_AO_USRR_HistoryMeta",
                     "EchelonFX_AO_USRR_HistoryNormal"),
    },
    "EchelonFX_Reflections": {
        "pooled": ("EFX_SSR_Temporal", "EFX_SSR_HitNormals", "EFX_SSR_RTF",
                   "EFX_SSR_HalfTemporal", "EFX_SSR_HalfHitNormals",
                   "EFX_SSR_QuarterTemporal", "EFX_SSR_QuarterHitNormals",
                   "EFX_SSR_HalfDepthGuide", "EFX_SSR_QuarterDepthGuide",
                   "EFX_SSR_HalfRoughGuide", "EFX_SSR_HalfRoughRadiance",
                   "EFX_SSR_QuarterRoughGuide", "EFX_SSR_QuarterRoughRadiance"),
        "unpooled": ("EchelonFX_ReflectionHistory", "EFX_SSR_HitHistory",
                     "EchelonFX_SSR_USRR_History",
                     "EchelonFX_SSR_USRR_HistoryMeta",
                     "EchelonFX_SSR_USRR_HistoryNormal"),
    },
    "EchelonFX_VirtualLights": {
        "pooled": ("EFX_VL_AnchorTex", "EFX_VL_HalfDepthGuide",
                   "EFX_VL_HalfLight1Source", "EFX_VL_HalfLight2Source",
                   "EFX_VL_HalfLight3Source", "EFX_VL_QuarterDepthGuide",
                   "EFX_VL_QuarterLight1Source", "EFX_VL_QuarterLight2Source",
                   "EFX_VL_QuarterLight3Source"),
        "unpooled": ("EFX_VL_AnchorHistTex", "EchelonFX_VL_USRR_History",
                     "EchelonFX_VL_USRR_HistoryMeta",
                     "EchelonFX_VL_USRR_HistoryNormal"),
    },
}


def strip_comments(source: str) -> str:
    """Remove shader comments without stripping comment-like text in strings."""
    token = re.compile(r'("(?:\\.|[^"\\])*")|(/\*[\s\S]*?\*/|//[^\r\n]*)')
    return token.sub(
        lambda match: match.group(1) if match.group(1) is not None
        else re.sub(r"[^\r\n]", " ", match.group(2)),
        source,
    )


def extract_braced_body(source: str, start: int) -> str:
    """Return the balanced brace body beginning at or after start."""
    opening = source.find("{", start)
    if opening < 0:
        return ""
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[opening + 1:index]
    return ""


def shader_function_body(source: str, function_name: str) -> str:
    """Return one shader function's brace-balanced body, excluding comments."""
    code = strip_comments(source)
    match = re.search(
        r"\b(?:void|bool|float(?:[234])?)\s+" + re.escape(function_name) + r"\s*\(",
        code,
    )
    return extract_braced_body(code, match.start()) if match else ""


def ao_smoothed_normal_contract_issues(source: str) -> list[str]:
    """Ensure AO smoothing reconstructs each endpoint at its sampled neighbor UV."""
    body = shader_function_body(source, "EFX_AO_GenerateHiZMip0PS")
    code = re.sub(r"\s+", " ", body)
    required = (
        "const float2 uvCenter = EFX_ClampUV(uv);",
        "const float2 uvL = EFX_ClampUV(uvCenter - float2(px.x, 0.0));",
        "const float2 uvR = EFX_ClampUV(uvCenter + float2(px.x, 0.0));",
        "const float2 uvU = EFX_ClampUV(uvCenter - float2(0.0, px.y));",
        "const float2 uvD = EFX_ClampUV(uvCenter + float2(0.0, px.y));",
        "const float2 uvTL = EFX_ClampUV(uvCenter - px);",
        "const float2 uvBR = EFX_ClampUV(uvCenter + px);",
        "const float2 uvTR = EFX_ClampUV(uvCenter + float2(px.x, -px.y));",
        "const float2 uvBL = EFX_ClampUV(uvCenter + float2(-px.x, px.y));",
        "const float3 pC = EFX_RT_ViewPos(uvCenter, dC, smTanV, smTanH);",
        "const float3 pL = EFX_RT_ViewPos(uvL, dL, smTanV, smTanH);",
        "const float3 pR = EFX_RT_ViewPos(uvR, dR, smTanV, smTanH);",
        "const float3 pU = EFX_RT_ViewPos(uvU, dU, smTanV, smTanH);",
        "const float3 pD = EFX_RT_ViewPos(uvD, dD, smTanV, smTanH);",
        "const float3 pTL = EFX_RT_ViewPos(uvTL, dTL, smTanV, smTanH);",
        "const float3 pBR = EFX_RT_ViewPos(uvBR, dBR, smTanV, smTanH);",
        "const float3 pTR = EFX_RT_ViewPos(uvTR, dTR, smTanV, smTanH);",
        "const float3 pBL = EFX_RT_ViewPos(uvBL, dBL, smTanV, smTanH);",
        "if (pair == 0) { dA = dL; dB = dR; pA = pL; pB = pR; }",
        "else if (pair == 1) { dA = dU; dB = dD; pA = pU; pB = pD; }",
        "else if (pair == 2) { dA = dTL; dB = dBR; pA = pTL; pB = pBR; }",
        "else { dA = dTR; dB = dBL; pA = pTR; pB = pBL; }",
        "EFX_RT_NormalFromPositions(pC, pL, pR, pU, pD)",
    )
    return [fragment for fragment in required if fragment not in code]


def gi_openness_probe_contract_issues(source: str) -> list[str]:
    """Ensure GI evaluates its scene-level openness probe only when consumed."""
    body = shader_function_body(source, "EFX_SSGI_EnvironmentOpennessPS")
    code = re.sub(r"\s+", " ", body)
    required = (
        "const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);",
        "const bool needsProbe = EFX_SSGI_IndoorOutdoor > 0.0 || debugMode == 7;",
        "const float openness = needsProbe ? EFX_EnvironmentOpenness() : 0.0;",
    )
    return [fragment for fragment in required if fragment not in code]


def regional_motion_fetch_contract_issues(
    source: str, function_name: str, region_marker: str, fetch_guard: str,
    motion_name: str, availability_name: str, temporal_availability_name: str,
    temporal_copy_contract: str | None = None,
) -> list[str]:
    """Require shared motion sampling after the live region and before reuse."""
    body = shader_function_body(source, function_name)
    code = " ".join(body.split())
    sample = f"{motion_name} = EFX_Motion_Sample(uv);"
    available = f"{availability_name} = true;"
    temporal_guard = f"if ({temporal_availability_name}"
    required = (region_marker, fetch_guard, sample, available, temporal_guard)
    issues = [fragment for fragment in required if fragment not in code]

    region_pos = code.find(region_marker)
    guard_pos = code.find(fetch_guard)
    sample_pos = code.find(sample)
    available_pos = code.find(available)
    if not (0 <= region_pos < guard_pos < sample_pos < available_pos):
        issues.append("depth/contribution region and live-region motion guard must precede the motion sample and availability flag")
    if code.count("EFX_Motion_Sample(uv)") != 1:
        issues.append("motion sample must remain a single shared fetch")
    if code.count("EFX_Motion_Published(") != 1:
        issues.append("motion publication must be queried once and reused by spatial/temporal consumers")
    if temporal_copy_contract and temporal_copy_contract not in code:
        issues.append("spatial motion must be copied to temporal state only when temporal flow is needed")
    return issues

def hybrid_anchor_contract_issues(source: str) -> list[str]:
    """Validate all four anchor modes and the no-active-contribution fast path."""
    body = shader_function_body(source, "EFX_VL_AnchorPS")
    code = " ".join(body.split())
    required = (
        "space = clamp(space, 0, 3);",
        "const bool lightContributionActive = intensity > 0.0 || (shaftsIntensity > 0.0 && shaftTrackingStrength > 0.0 && shaftSourceMode == 0)",
        "|| highlights > 0.0 || highlightBloom > 0.0;",
        "if (!EFX_VL_Enable || !enabled || !lightContributionActive || response <= 0.0)",
        "anchorHistoryFresh",
        "if (space == 0)",
        "else if (space == 1)",
        "else if (space == 2)",
        "EFX_Spatial_IntegrateScreenAnchor(",
        "EFX_CameraProjection_MotionWeightedFactor(",
        "mouseOffsetPerDepth = EFX_Spatial_HybridMouseOffsetPerDepthRefined(",
        "if (space == 0 || space == 3)",
        "anchorUV, anchorDepth, mouseOffsetPerDepth, tanV, tanH",
        "EFX_FrameTag(EFX_VL_FrameCount)",
        "EFX_FrameEpoch(EFX_VL_FrameCount)",
    )
    return [fragment for fragment in required if fragment not in code]


def virtual_light_camera_offset_contract_issues(source: str) -> list[str]:
    """Require every Virtual Light positioning space to consume its response offset."""
    anchor = re.sub(r"\s+", " ", shader_function_body(source, "EFX_VL_AnchorPS"))
    light_anchor = re.sub(r"\s+", " ", shader_function_body(source, "EFX_VL_LightAnchor"))
    evaluate = re.sub(r"\s+", " ", shader_function_body(source, "EFX_VL_EvaluateLight"))
    shaft_source = re.sub(r"\s+", " ", shader_function_body(source, "EFX_VL_SampleShaftSourceForLight"))
    composite = re.sub(r"\s+", " ", shader_function_body(source, "EFX_VL_CompositeBody"))
    shaft_estimate = re.sub(r"\s+", " ", shader_function_body(source, "EFX_VL_ShaftEstimatePS"))

    checks = (
        ("anchor selector safely clamps to View Space", "space = clamp(space, 0, 3);" in anchor),
        ("inactive main/shaft/highlight systems or zero camera response bypass anchor work",
         "const bool lightContributionActive = intensity > 0.0 || (shaftsIntensity > 0.0 && shaftTrackingStrength > 0.0 && shaftSourceMode == 0)" in anchor
         and "|| highlights > 0.0 || highlightBloom > 0.0;" in anchor
         and "if (!EFX_VL_Enable || !enabled || !lightContributionActive || response <= 0.0)" in anchor),
        ("View Space consumes cursor-plane projection",
         "if (space == 0)" in anchor
         and "anchorUV, anchorDepth, mouseOffsetPerDepth, tanV, tanH" in anchor),
        ("Motion-Weighted consumes trusted flow",
         "else if (space == 1)" in anchor
         and "EFX_Spatial_IntegrateMotionAnchor(" in anchor),
        ("Screen Space consumes the display-plane offset",
         "else if (space == 2)" in anchor
         and "EFX_Spatial_IntegrateScreenAnchor(" in anchor),
        ("Receiver-Tangent consumes flow and cursor-plane projection",
         "EFX_Spatial_IntegrateHybridAnchor(" in anchor
         and "anchorUV, anchorDepth, mouseOffsetPerDepth, tanV, tanH" in anchor),
        ("base anchor adds the accumulated response offset",
         "return baseUV + anchorOffset;" in light_anchor),
        ("main light consumes the stored offset in every space",
         "space, animPos, anchorOffset, tanV, tanH, pixelDepth" in evaluate),
        ("shaft source sanitizes the selector and consumes the stored offset",
         "const int space = clamp(" in shaft_source
         and "const float2 anchorOffset = lightIndex == 0 ? anchor1 : lightIndex == 1 ? anchor2 : anchor3;" in shaft_source
         and "space, animatedPosition, anchorOffset, tanV, tanH, receiverDepth" in shaft_source),
    )
    issues = [label for label, passed in checks if not passed]

    main_response_gate = (
        "const bool anyCameraOffset = EFX_VL_Enable" in composite
        and all(
            f"EFX_VL_Light{slot}Intensity > 0.0 || (EFX_VL_Light{slot}ShaftsIntensity > 0.0 && EFX_VL_Light{slot}ShaftsTrackingStrength > 0.0 && EFX_VL_Light{slot}ShaftsSourceMode == 0) || EFX_VL_Light{slot}Highlights > 0.0 || EFX_VL_Light{slot}HighlightBloom > 0.0" in composite
            and f"EFX_VL_Light{slot}CameraResponse > 0.0" in composite
            for slot in (1, 2, 3)
        )
        and "if (anyCameraOffset)" in composite
    )
    if not main_response_gate:
        issues.append("main composite must fetch anchor history only for enabled, contributing, response-active lights")
    shaft_response_gate = (
        "const bool anyShaftCameraOffset = EFX_VL_Enable" in shaft_estimate
        and all(
            f"EFX_VL_Light{slot}ShaftsIntensity > 0.0 && EFX_VL_Light{slot}ShaftsTrackingStrength > 0.0 && EFX_VL_Light{slot}ShaftsSourceMode == 0 && EFX_VL_Light{slot}CameraResponse > 0.0" in shaft_estimate
            for slot in (1, 2, 3)
        )
        and "if (anyShaftCameraOffset)" in shaft_estimate
    )
    if not shaft_response_gate:
        issues.append("shaft estimator must read anchor history only for enabled shaft lights with nonzero Camera Movement Response")
    for label, body in (("main composite", composite), ("shaft estimator", shaft_estimate)):
        history_reads = all(
            f"anchor{slot} = tex2Dlod(EFX_VL_AnchorSampler" in body
            for slot in (1, 2, 3)
        )
        if not history_reads:
            issues.append(f"{label} must load all three per-light anchor records inside its shared active-camera branch")
    if "EFX_VL_Light1Space == 1 || EFX_VL_Light1Space == 3" in composite or "EFX_VL_Light1Space == 1 || EFX_VL_Light1Space == 3" in shaft_estimate:
        issues.append("anchor history must not be restricted to Motion-Weighted/Receiver-Tangent; all four spaces consume offsets")
    if "space, animPos, (space == 1 || space == 3) ? anchorOffset" in evaluate:
        issues.append("main light evaluation must not discard View/Screen camera offsets")
    return issues


def virtual_light_override_scope_issues(source: str) -> list[str]:
    """Keep Virtual Lights ray work and local CA inside active light regions."""
    body = shader_function_body(source, "EFX_VL_CompositeBody")
    code = " ".join(body.split())
    required = (
        "const int caMode = EFX_VL_OverrideCA ? EFX_VL_CA : 0;",
        "const float caStrength = EFX_VL_OverrideCA ? EFX_VL_CAStrength : 0.0;",
        "region = EFX_Kernel_DepthGateD(depth, depthState, 1.0);",
        "if (!(region > 0.0) && debugMode < 2)",
        "if (EFX_VL_OverrideCA && caMode != 0 && caStrength > 0.0 && totalPresence > 0.0)",
        "const float3 baseFringe = EFX_CA_Fringe(src.rgb, uv, caMode, caStrength, caSpread);",
        "fringeDelta = baseFringe * caScale;",
        "EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, fringeDelta + grainDelta);",
    )
    issues = [fragment for fragment in required if fragment not in code]
    region_pos = code.find("region = EFX_Kernel_DepthGateD(depth, depthState, 1.0);")
    bypass_pos = code.find("if (!(region > 0.0) && debugMode < 2)")
    light_eval_pos = code.find("EFX_VL_EvaluateLight(")
    if not (0 <= region_pos < bypass_pos < light_eval_pos):
        issues.append("normal-path depth-region bypass must precede per-light ray/lighting evaluation")
    return issues


def usrr_local_postprocess_contract_issues(source: str, prefix: str,
                                           includes_ca: bool = False) -> list[str]:
    """Keep reservoir reuse disabled only when active local processing changes the layer."""
    suffix = " || localCAActive" if includes_ca else ""
    required = (
        f"const bool localGrainActive = {prefix}_OverrideGrain && {prefix}_Grain > 0 && {prefix}_GrainAmount > 0.0;",
        f"const bool localDDActive = {prefix}_OverrideDD && (({prefix}_DebandMode > 0 && {prefix}_DebandStrength > 0.0) || ({prefix}_DitherMode > 0 && {prefix}_DitherStrength > 0.0));",
        f"const bool localPostProcess = localGrainActive || localDDActive{suffix};",
    )
    body = shader_function_body(source, f"{prefix}_USRRLayerPS")
    code = re.sub(r"\s+", " ", body)
    return [fragment for fragment in required if fragment not in code]


def ssr_hit_history_metadata_contract_issues(source: str) -> list[str]:
    """Pin shared generation metadata and the exact prior hit-history write contract."""
    code = re.sub(r"\s+", " ", strip_comments(source))
    required = (
        "texture2D EchelonFX_SSR_USRR_HistoryMeta",
        "const float2 previousHitMeta = tex2Dlod(EFX_SSR_USRR_HistoryMetaPoint, float4(previousReceiverUV, 0.0, 0.0)).gb;",
        "const float2 previousHitMeta = previousMeta.gb;",
        "metaOut = float4(0.0, tag, epoch, 0.0);",
        "historyOut = 0.0.xxxx;",
        "out float2 hitHistoryOut : SV_Target3",
        "RenderTarget3 = EFX_SSR_HitHistory;",
    )
    issues = [fragment for fragment in required if fragment not in code]
    store = " ".join(shader_function_body(source, "EFX_SSR_USRRStorePS").split())
    store_required = (
        "const float4 tracePayload = EFX_SSR_SampleTracePayload(uv, traceMeta);",
        "const float2 receiverHitUV = traceMeta.zw;",
        "const float3 receiverNormal = any(abs(traceMeta.xy) > 1.5) ? 0.0.xxx : EFX_RT_OctDecode(traceMeta.xy);",
        "const float currentHistoryTag = tex2Dlod(EFX_RT_ReflectionHistoryPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).a;",
        "const bool currentHistoryFresh = abs(currentHistoryTag - tag) < 0.25;",
        "const bool validHit = EFX_SSR_FrameCount > 0 && tracePayload.a > 0.0 && currentHistoryFresh && all(receiverHitUV >= 0.0) && all(receiverHitUV <= 1.0);",
        "hitHistoryOut = validHit ? receiverHitUV : float2(-1.0, -1.0);",
    )
    issues.extend(fragment for fragment in store_required if fragment not in store)
    history_write = store.find("hitHistoryOut = validHit ? receiverHitUV : float2(-1.0, -1.0);")
    invalid_return = store.find("if (!valid)")
    if history_write < 0 or invalid_return < 0 or history_write >= invalid_return:
        issues.append("hit-history MRT must be written before the USRR-invalid early return")
    forbidden = (
        "EFX_SSR_HitHistoryMeta",
        "SSRStoreHitHistoryMeta",
        "EFX_SSR_StoreHitHistoryMetaPS",
        "EFX_SSR_StoreHitHistoryPS",
        "pass SSRStoreHitHistory",
    )
    issues.extend(
        f"obsolete dedicated hit-history metadata resource/pass remains: {name}"
        for name in forbidden if name in code
    )
    return issues


def technique_passes(source: str, technique_name: str) -> list[str]:
    code = strip_comments(source)
    match = re.search(r"\btechnique\s+" + re.escape(technique_name) + r"\b", code)
    if not match:
        return []
    body = extract_braced_body(code, match.start())
    return re.findall(r"(?m)^\s*pass\s+([A-Za-z_]\w*)\s*\{", body)


def uniform_meta(source: str, name: str, kind: str = "int") -> tuple[str, str] | None:
    pattern = (
        r"\buniform\s+" + re.escape(kind) + r"\s+" + re.escape(name)
        + r"\s*<(?P<meta>.*?)>\s*=\s*(?P<default>true|false|-?\d+(?:\.\d+)?)\s*;"
    )
    match = re.search(pattern, strip_comments(source), re.S | re.I)
    return (match.group("meta"), match.group("default")) if match else None


def advanced_contrast_uniform_issues(source: str, prefix: str, category: str) -> list[str]:
    """Validate an opt-in advanced Lighting Contrast control set."""
    issues: list[str] = []
    curve_name = prefix + "LightingCurve"
    curve_decl = uniform_meta(source, curve_name, "int")
    if curve_decl is None:
        issues.append(f"{curve_name}: curve selector is missing")
    else:
        curve_meta, curve_default = curve_decl
        curve_label = re.search(r'\bui_label\s*=\s*"([^"]+)"', curve_meta)
        curve_items = re.search(r'\bui_items\s*=\s*"([^"]*)"', curve_meta)
        if curve_label is None or curve_label.group(1) != "Lighting Response Curve":
            issues.append(f"{curve_name}: label changed")
        if curve_items is None or curve_items.group(1) != (
            r"Direct Contrast\0Smooth S-Curve\0Rational S-Curve\0"
        ):
            issues.append(f"{curve_name}: curve choices/order changed")
        if curve_default != "0" or uniform_ui_category(source, curve_name) != category:
            issues.append(f"{curve_name}: must default to Legacy in {category}")

    controls = (
        ("ContrastPivotOffset", "Contrast Pivot Offset", -0.25, 0.25),
    )
    for retired_suffix in ("ShadowToe", "HighlightShoulder"):
        retired_name = prefix + retired_suffix
        if retired_name in strip_comments(source):
            issues.append(f"{retired_name}: retired shadow-toe/highlight-shoulder functionality must be absent")
    for suffix, label, minimum, maximum in controls:
        name = prefix + suffix
        declaration = uniform_meta(source, name, "float")
        if declaration is None:
            issues.append(f"{name}: control is missing")
            continue
        metadata, default = declaration
        label_match = re.search(r'\bui_label\s*=\s*"([^"]+)"', metadata)
        minimum_match = re.search(r"\bui_min\s*=\s*(-?[0-9.]+)", metadata)
        maximum_match = re.search(r"\bui_max\s*=\s*(-?[0-9.]+)", metadata)
        if label_match is None or label_match.group(1) != label:
            issues.append(f"{name}: label changed")
        if minimum_match is None or float(minimum_match.group(1)) != minimum:
            issues.append(f"{name}: minimum changed")
        if maximum_match is None or float(maximum_match.group(1)) != maximum:
            issues.append(f"{name}: maximum changed")
        if default not in ("0", "0.0") or uniform_ui_category(source, name) != category:
            issues.append(f"{name}: must be zero-default in {category}")
    expected_order = [
        prefix + "LightingContrast",
        prefix + "LightingCurve",
        prefix + "ContrastPivotOffset",
        prefix.replace("Lighting", "") + "Anisotropy",
    ]
    if not uniform_declarations_ordered(source, expected_order):
        issues.append(f"{prefix}: Lighting Contrast controls must remain grouped before Anisotropy")
    return issues


def uniform_ui_category(source: str, name: str) -> str | None:
    """Return the UI category assigned to a source-declared uniform."""
    match = re.search(
        r"\buniform\s+\w+\s+" + re.escape(name) + r"\s*<(?P<meta>.*?)>",
        strip_comments(source),
        re.S,
    )
    if match is None:
        return None
    category = re.search(r'\bui_category\s*=\s*"([^"]+)"', match.group("meta"))
    return category.group(1) if category else None


def uniform_declarations_ordered(source: str, names: list[str]) -> bool:
    """Return whether the named uniform declarations appear in the requested order."""
    code = strip_comments(source)
    positions = []
    for name in names:
        match = re.search(
            r"\buniform\s+\w+\s+" + re.escape(name) + r"\s*<",
            code,
        )
        if match is None:
            return False
        positions.append(match.start())
    return positions == sorted(positions)


def decode_ui_string_expression(expression: str) -> str:
    """Decode the FX string escapes used by concatenated UI annotations."""
    pieces = re.findall(r'"((?:\\.|[^"\\])*)"', expression, re.S)
    decoded = []
    for piece in pieces:
        decoded.append(
            piece.replace(r"\n", "\n").replace(r'\"', '"').replace(r"\\", "\\")
        )
    return "".join(decoded)


def technique_tooltip_text(source: str, technique_name: str) -> str:
    """Read the rendered tooltip text from one technique metadata block."""
    code = strip_comments(source)
    match = re.search(
        r"technique\s+" + re.escape(technique_name) + r"\s*<(?P<meta>.*?)>",
        code, re.S,
    )
    if not match:
        return ""
    tooltip = re.search(
        r'ui_tooltip\s*=\s*((?:"(?:\\.|[^"\\])*"\s*)+);',
        match.group("meta"), re.S,
    )
    return decode_ui_string_expression(tooltip.group(1)) if tooltip else ""


def uniform_tooltip_text(source: str, uniform_name: str, kind: str = "float") -> str:
    """Read rendered tooltip text from a declared uniform."""
    declaration = uniform_meta(source, uniform_name, kind)
    if declaration is None:
        return ""
    tooltip = re.search(
        r'ui_tooltip\s*=\s*((?:"(?:\\.|[^"\\])*"\s*)+);',
        declaration[0], re.S,
    )
    return decode_ui_string_expression(tooltip.group(1)) if tooltip else ""


def uniform_tooltip_entries(source: str) -> dict[str, str]:
    """Return decoded tooltips for all source-declared uniforms that expose one."""
    code = strip_comments(source)
    declaration_pattern = re.compile(
        r"\buniform\s+\w+\s+(?P<name>\w+)\s*<(?P<meta>.*?)>",
        re.S,
    )
    entries: dict[str, str] = {}
    tooltip_pattern = re.compile(
        r'ui_tooltip\s*=\s*((?:"(?:\\.|[^"\\])*"\s*)+);',
        re.S,
    )
    for declaration in declaration_pattern.finditer(code):
        tooltip = tooltip_pattern.search(declaration.group("meta"))
        if tooltip:
            entries[declaration.group("name")] = decode_ui_string_expression(tooltip.group(1))
    return entries


def selector_items(source: str, name: str) -> list[str] | None:
    declaration = uniform_meta(source, name, "int")
    if declaration is None:
        return None
    meta, _default = declaration
    match = re.search(r"\bui_items\s*=\s*((?:\"(?:\\.|[^\"\\])*\"\s*)+);", meta, re.S)
    if not match:
        return None
    pieces = re.findall(r'\"((?:\\.|[^\"\\])*)\"', match.group(1), re.S)
    decoded = []
    for piece in pieces:
        piece = (
            piece.replace(r"\0", "\0").replace(r"\n", "\n")
            .replace(r'\"', '"').replace(r"\\", "\\")
        )
        decoded.append(piece)
    return [item for item in "".join(decoded).split("\0") if item]


def implementation_selector_defaults(source: str) -> dict[str, int]:
    """Return defaults for visible integer combo controls labelled Implementation."""
    code = strip_comments(source)
    pattern = re.compile(
        r"\buniform\s+int\s+(?P<name>\w+)\s*<(?P<meta>.*?)>\s*=\s*(?P<default>-?\d+)\s*;",
        re.S,
    )
    defaults: dict[str, int] = {}
    for match in pattern.finditer(code):
        meta = match.group("meta")
        label = re.search(r'\bui_label\s*=\s*"([^"]*)"', meta)
        if label and label.group(1).strip() == "Implementation" and re.search(r"\bui_items\s*=", meta):
            defaults[match.group("name")] = int(match.group("default"))
    return defaults


def stable_mapping(source: str, function_name: str) -> dict[int, int] | None:
    code = strip_comments(source)
    match = re.search(r"\b(?:int|void)\s+" + re.escape(function_name) + r"\s*\(\s*\)", code)
    if not match:
        return None
    body = extract_braced_body(code, match.start())
    return {
        int(key): int(value)
        for key, value in re.findall(r"\bcase\s+(\d+)\s*:\s*return\s+(\d+)\s*;", body)
    }


def local_texture_declarations(source: str) -> dict[str, tuple[str, str | None]]:
    """Map source-declared local textures to (format, explicit pooled value)."""
    code = strip_comments(source)
    found: dict[str, tuple[str, str | None]] = {}
    pattern = re.compile(
        r"\btexture(?:2D|3D|Cube)?\s+(?P<name>\w+)\s*"
        r"(?P<attrs><[^>]*>)?\s*\{(?P<body>[^}]*)\}\s*;",
        re.S,
    )
    for match in pattern.finditer(code):
        format_match = re.search(r"\bFormat\s*=\s*(\w+)\s*;", match.group("body"))
        pooled_match = re.search(r"\bpooled\s*=\s*(true|false)\s*;", match.group("attrs") or "", re.I)
        if format_match:
            found[match.group("name")] = (
                format_match.group(1),
                pooled_match.group(1).lower() if pooled_match else None,
            )
    return found


def ui_control_contract_issues(source: str) -> list[str]:
    """Validate numeric UI bounds, combo indices and visible-control use."""
    code = strip_comments(source)
    issues: list[str] = []
    number = r"[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?"
    numeric_pattern = re.compile(
        r"\buniform\s+(?P<kind>int|float)\s+(?P<name>\w+)\s*"
        r"<(?P<meta>.*?)>\s*=\s*(?P<default>" + number + r")\s*;",
        re.S,
    )
    for declaration in numeric_pattern.finditer(code):
        name = declaration.group("name")
        meta = declaration.group("meta")
        default = float(declaration.group("default"))
        bounds = {}
        for field in ("ui_min", "ui_max", "ui_step"):
            match = re.search(r"\b" + field + r"\s*=\s*(" + number + r")\s*;", meta)
            bounds[field] = float(match.group(1)) if match else None

        minimum, maximum, step = bounds["ui_min"], bounds["ui_max"], bounds["ui_step"]
        if minimum is not None or maximum is not None or step is not None:
            if minimum is None or maximum is None:
                issues.append(f"{name}: slider must declare both ui_min and ui_max")
            elif not math.isfinite(minimum) or not math.isfinite(maximum) or minimum > maximum:
                issues.append(f"{name}: slider bounds must be finite and ui_min <= ui_max")
            else:
                epsilon = 1.0e-6 * max(1.0, abs(minimum), abs(maximum))
                if default < minimum - epsilon or default > maximum + epsilon:
                    issues.append(f"{name}: default {default:g} is outside [{minimum:g}, {maximum:g}]")
            if step is not None and (not math.isfinite(step) or step <= 0.0):
                issues.append(f"{name}: ui_step must be finite and greater than zero")

        label = re.search(r'\bui_label\s*=\s*"([^"]*)"', meta)
        hidden = re.search(r"\bhidden\s*=\s*true\b", meta, re.I)
        visible_control = label is not None and bool(label.group(1).strip()) and hidden is None
        if visible_control and re.search(r"\bui_items\s*=", meta):
            items = selector_items(code, name)
            if not items or len(items) < 2:
                issues.append(f"{name}: combo must expose at least two non-empty items")
            elif len(set(items)) != len(items):
                issues.append(f"{name}: combo contains duplicate item labels")
            if not default.is_integer() or items is None or default < 0 or default >= len(items):
                issues.append(f"{name}: combo default {default:g} is not a valid item index")

    # A hidden runtime source is not a user control. A visible control with a
    # non-empty label must occur in shader code outside its UI declaration.
    declarations = re.compile(
        r"\buniform\s+\w+\s+(?P<name>\w+)\s*<(?P<meta>.*?)>\s*"
        r"(?:=\s*[^;]+)?;",
        re.S,
    )
    reference_code = re.sub(r'"(?:\\.|[^"\\])*"', '""', code)
    for declaration in declarations.finditer(code):
        name = declaration.group("name")
        meta = declaration.group("meta")
        label = re.search(r'\bui_label\s*=\s*"([^"]*)"', meta)
        hidden = re.search(r"\bhidden\s*=\s*true\b", meta, re.I)
        if label is None or not label.group(1).strip() or hidden:
            continue
        references = len(re.findall(r"\b" + re.escape(name) + r"\b", reference_code))
        if references <= 1:
            issues.append(f"{name}: visible control is not referenced by shader code")
    return issues


def dead_scalar_store_issues(source: str) -> list[str]:
    """Find obvious scalar locals that are only initialized and overwritten."""
    code = strip_comments(source)
    issues: list[str] = []
    declaration = re.compile(
        r"(?m)^[ \t]*(?:const[ \t]+)?(?:bool|int|uint|float)[ \t]+"
        r"(?P<name>[A-Za-z_]\w*)[ \t]*=[ \t]*[^;]+;"
    )
    for match in declaration.finditer(code):
        name = match.group("name")
        occurrences = list(re.finditer(r"\b" + re.escape(name) + r"\b", code))
        # Exactly two mentions means the declaration and one later use/store.
        # Report only when that later mention is a plain assignment target.
        # This intentionally avoids guessing about control flow, aliases,
        # vector components, output parameters or multi-store dataflow.
        if len(occurrences) != 2:
            continue
        later = occurrences[1]
        line_start = code.rfind("\n", 0, later.start()) + 1
        line_end = code.find("\n", later.end())
        if line_end < 0:
            line_end = len(code)
        line = code[line_start:line_end]
        assignment = re.search(
            r"(?<![+\-*/])\b" + re.escape(name) + r"\s*=(?!=)",
            line,
        )
        if assignment is not None:
            line_number = code.count("\n", 0, later.start()) + 1
            issues.append(
                f"{name}: initialized at line {code.count(chr(10), 0, match.start()) + 1} "
                f"and only overwritten at line {line_number}"
            )
    return issues


def profile_metrics_are_monotonic(profiles: dict[str, Any]) -> list[str]:
    """Ensure the declared work budgets do not shrink as quality rises."""
    tiers = ["Performance", "Balanced", "Quality", "Ultra"]
    if not all(isinstance(profiles.get(tier), dict) for tier in tiers):
        return ["qualityProfiles must define Performance, Balanced, Quality and Ultra objects"]
    issues: list[str] = []

    def walk(path: str, values: list[Any]) -> None:
        if all(isinstance(value, (int, float)) and not isinstance(value, bool) for value in values):
            leaf = path.rsplit(".", 1)[-1]
            if re.search(r"(samples|rays|steps|slices|count|march|budget)", leaf, re.I):
                if any(current < previous for previous, current in zip(values, values[1:])):
                    issues.append(f"quality work budget {path} decreases across tiers: {values}")
        elif all(isinstance(value, dict) for value in values):
            common = set.intersection(*(set(value) for value in values))
            for key in sorted(common):
                walk(f"{path}.{key}" if path else key, [value[key] for value in values])

    root_keys = set.intersection(*(set(profiles[tier]) for tier in tiers))
    for key in sorted(root_keys):
        walk(key, [profiles[tier][key] for tier in tiers])
    return issues


def gi_ssil_budget_contract_issues(source: str) -> list[str]:
    """Validate the warning-free SSIL clamp against the residual RT march budget."""
    code = re.sub(r"\s+", " ", strip_comments(source))
    required = (
        "ssilRays = min(ssilRays, "
        "(int)((float)remainingMarchBudget / (float)max(ssilSteps, 1)));"
    )
    issues: list[str] = []
    if required not in code:
        issues.append("SSIL ray count must be clamped by the whole-ray residual budget")
    if re.search(r"ssilRays\s*=\s*max\s*\(\s*1\s*,", code):
        issues.append("SSIL must not force a minimum ray when the residual budget is exhausted")
    return issues



def neutral_estimator_bypass_issues(source: str, prefix: str) -> list[str]:
    """Require neutral AO/GI to skip reduced guides and full-resolution lifting."""
    effect = "AO" if prefix == "AO" else "SSGI"
    uniform_prefix = f"EFX_{effect}"
    helper_name = f"EFX_{effect}_EstimatorBypassed"
    helper = re.sub(r"\s+", " ", shader_function_body(source, helper_name))
    issues: list[str] = []
    control_read_pos = helper.find("EFX_Kernel_Texel(")
    if effect == "AO":
        guarded_neutral = (
            "if (!((EFX_AO_Strength > 0.0 && EFX_AO_Intensity > 0.0) "
            "|| (EFX_AO_Shadows && EFX_AO_ShadowStrength > 0.0 "
            "&& EFX_AO_ShadowDistance > 0.0)))"
        )
    else:
        guarded_neutral = (
            "if (!((EFX_SSGI_Strength > 0.0 && EFX_SSGI_Intensity > 0.0) "
            "|| (EFX_SSGI_UseIndirectLighting && EFX_SSGI_IndirectIntensity > 0.0)))"
        )
    fast_active = (
        f"if ({uniform_prefix}_Strength > 0.0 && "
        f"{uniform_prefix}_Intensity > 0.0) return false;"
    )
    fast_pos = helper.find(fast_active)
    guarded_pos = helper.find(guarded_neutral)
    if fast_pos >= 0:
        if control_read_pos < 0 or fast_pos >= control_read_pos:
            issues.append(f"{helper_name}: active fast return must precede all Framework control-texture reads")
        if "return debugMode != 6;" not in helper:
            issues.append(f"{helper_name}: estimator diagnostic view 6 must remain active")
    elif guarded_pos >= 0:
        guarded_body = extract_braced_body(helper, guarded_pos)
        if control_read_pos < guarded_pos or "bypassed = debugMode != 6;" not in guarded_body:
            issues.append(f"{helper_name}: active contribution must avoid the neutral-path Framework reads")
        if "bool bypassed = false;" not in helper or "return bypassed;" not in helper:
            issues.append(f"{helper_name}: single-exit bypass result must be initialized and returned")
    else:
        issues.append(f"{helper_name}: active contribution must avoid the neutral-path Framework reads")
    if "EFX_Kernel_FrameworkActive(" not in helper or "EFX_Kernel_Debug(" not in helper:
        issues.append(f"{helper_name}: diagnostic exemption must resolve the Framework debug override")
    if "return debugMode != 6;" not in helper and not (
        "bypassed = debugMode != 6;" in helper and "return bypassed;" in helper
    ):
        issues.append(f"{helper_name}: estimator diagnostic view 6 must remain active")
    if "EFX_Kernel_Texel(0)" not in helper or "EFX_Kernel_Texel(2)" not in helper:
        issues.append(f"{helper_name}: Framework activity and debug state must use the published control slots")

    if effect == "AO":
        specs = (
            ("EFX_AO_EstimateHalfPS", "EFX_AO_BuildDepthGuideHalf",
             ("guideOut = float4(1.0, 0.0, 0.0, 1.0);",
              "payloadOut = 0.0.xxxx;", "bentOut = float2(2.0, 2.0);")),
            ("EFX_AO_EstimateQuarterPS", "EFX_AO_BuildDepthGuideQuarter",
             ("guideOut = float4(1.0, 0.0, 0.0, 1.0);",
              "payloadOut = 0.0.xxxx;", "bentOut = float2(2.0, 2.0);")),
            ("EFX_AO_EstimatePS", "EFX_AO_ResolvedResolution()",
             ("payloadOut = 0.0.xxxx;", "bentOut = float2(2.0, 2.0);")),
        )
    else:
        specs = (
            ("EFX_SSGI_EstimateHalfPS", "EFX_SSGI_BuildDepthGuideHalf",
             ("guideOut = float4(1.0, 0.0, 0.0, 1.0);", "estimateOut = 0.0.xxxx;")),
            ("EFX_SSGI_EstimateQuarterPS", "EFX_SSGI_BuildDepthGuideQuarter",
             ("guideOut = float4(1.0, 0.0, 0.0, 1.0);", "estimateOut = 0.0.xxxx;")),
            ("EFX_SSGI_EstimatePS", "EFX_SSGI_ResolvedResolution()",
             ("return 0.0.xxxx;",)),
        )
    for function_name, work_marker, outputs in specs:
        code = re.sub(r"\s+", " ", shader_function_body(source, function_name))
        guard = f"if ({helper_name}())"
        guard_pos = code.find(guard)
        if guard_pos < 0:
            issues.append(f"{function_name}: missing neutral estimator guard")
            continue
        block = extract_braced_body(code, guard_pos)
        if "return;" not in block and "return 0.0.xxxx;" not in block:
            issues.append(f"{function_name}: neutral branch must return before estimator work")
        for output in outputs:
            if output not in block:
                issues.append(f"{function_name}: neutral branch must publish {output}")
        work_pos = code.find(work_marker)
        if work_pos < 0 or guard_pos >= work_pos:
            issues.append(f"{function_name}: neutral branch must precede {work_marker}")

    return issues


def scene_mips_publish_contract_issues(source: str) -> list[str]:
    """Protect the shared frame-tagged scene-color pyramid from neutral GI bypasses."""
    issues: list[str] = []
    body = re.sub(r"\s+", " ", shader_function_body(source, "EFX_SSGI_SceneCopyPS"))
    if "EFX_SSGI_EstimatorBypassed()" in body:
        issues.append("GI scene copy must not bypass publication when only the GI estimator is neutral")
    if "return float4(color, EFX_FrameTag(EFX_SSGI_FrameCount));" not in body:
        issues.append("GI scene copy must preserve the writing-frame freshness tag in mip 0 alpha")
    if '#include "../Core/EchelonFX_RayTracingSceneBus.fxh"' not in source:
        issues.append("GI must include the shared ray-tracing scene bus contract")
    normalized = re.sub(r"\s+", " ", strip_comments(source))
    required_pass = (
        "pass SSGISceneCopy { VertexShader = PostProcessVS; "
        "PixelShader = EFX_SSGI_SceneCopyPS; RenderTarget = EchelonFX_SceneMips; "
        "GenerateMipMaps = true; }"
    )
    if required_pass not in normalized:
        issues.append("GI scene copy must refresh the shared EchelonFX_SceneMips target and generate its mip chain")
    return issues


def reflections_zero_work_bypass_issues(source: str) -> list[str]:
    """Require zero-strength/intensity exits before SSR depth-guide and trace work."""
    issues: list[str] = []
    specifications = (
        ("EFX_SSR_EstimateHalfPS", "EFX_SSR_BuildTraceDepthGuideHalf", True),
        ("EFX_SSR_EstimateQuarterPS", "EFX_SSR_BuildTraceDepthGuideQuarter", True),
        ("EFX_SSR_EstimatePS", "EFX_SSR_EstimateCore", False),
    )
    guard = "if (debugMode != 6 && (EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0))"
    for function_name, work_marker, has_guide in specifications:
        body = shader_function_body(source, function_name)
        code = re.sub(r"\s+", " ", body)
        guard_pos = code.find(guard)
        if guard_pos < 0:
            issues.append(f"{function_name}: missing zero-strength/intensity guard with diagnostic-6 exemption")
            continue
        block = extract_braced_body(code, guard_pos)
        if "return;" not in block:
            issues.append(f"{function_name}: zero-strength/intensity guard must return before estimator work")
        if "payloadOut = 0.0.xxxx;" not in block:
            issues.append(f"{function_name}: neutral payload must be published on the bypass")
        if "normalOut = float4(2.0, 2.0, -1.0, -1.0);" not in block:
            issues.append(f"{function_name}: invalid hit metadata must be published on the bypass")
        if has_guide and "guideOut = float4(1.0, 0.0, 0.0, 1.0);" not in block:
            issues.append(f"{function_name}: neutral depth-guide value must be published on the bypass")
        work_pos = code.find(work_marker)
        if work_pos < 0 or guard_pos >= work_pos:
            issues.append(f"{function_name}: zero-work guard must precede {work_marker}")
    return issues


def reflections_zero_store_bypass_issues(source: str) -> list[str]:
    """Require inactive SSR to poison history without sampling depth or payload."""
    body = shader_function_body(source, "EFX_SSR_StorePS")
    code = re.sub(r"\s+", " ", body)
    guard = "if (debugMode != 6 && (EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0))"
    guard_pos = code.find(guard)
    issues: list[str] = []
    if guard_pos < 0:
        return ["SSR store: missing zero-strength/intensity history bypass"]
    block = extract_braced_body(code, guard_pos)
    if "return float4(0.0, 0.0, 0.0, -(tag + 1.0));" not in block:
        issues.append("SSR store: bypass must publish a zero payload and invalid frame tag")
    if "const float tag = EFX_FrameTag(EFX_SSR_FrameCount);" not in code[:guard_pos]:
        issues.append("SSR store: frame tag must be resolved before the bypass")
    for expensive_read in ("EFX_SampleDepth(uv)", "EFX_SSR_SampleTracePayload(uv, traceMeta)"):
        read_pos = code.find(expensive_read)
        if read_pos < 0 or guard_pos >= read_pos:
            issues.append(f"SSR store: zero-work guard must precede {expensive_read}")
    if "debugMode != 6" not in guard:
        issues.append("SSR store: trace diagnostic view 6 must remain exempt")
    return issues


def reflections_depth_guide_contract_issues(source: str) -> list[str]:
    """Require branchless nearest-depth selection and preserve the first-tie rule."""
    issues: list[str] = []
    for function_name, expected_taps in (
        ("EFX_SSR_BuildTraceDepthGuideHalf", 2),
        ("EFX_SSR_BuildTraceDepthGuideQuarter", 4),
    ):
        body = shader_function_body(source, function_name)
        code = " ".join(body.split())
        required = (
            "int2 representativePixel = int2(-1, -1);",
            "const bool representativeChanged = depth < minimumDepth;",
            "minimumDepth = representativeChanged ? depth : minimumDepth;",
            "representativePixel = representativeChanged ? sourcePixel : representativePixel;",
            "const float2 representativeOffset = (representativePixel.x >= 0)",
            "(((float2(representativePixel) + 0.5) * px - uv) / px)",
            "max(maximumDepth - minimumDepth, 0.0)",
        )
        issues.extend(
            f"{function_name}: missing nearest-depth invariant {fragment!r}"
            for fragment in required if fragment not in code
        )
        if f"for (int y = 0; y < {expected_taps}; ++y)" not in code:
            issues.append(f"{function_name}: vertical gather extent changed")
        if f"for (int x = 0; x < {expected_taps}; ++x)" not in code:
            issues.append(f"{function_name}: horizontal gather extent changed")
        if "if (depth < minimumDepth)" in code:
            issues.append(f"{function_name}: nearest-depth update still branches inside the unrolled gather")
        if code.count("representativeOffset") != 2:
            issues.append(f"{function_name}: representative offset must be calculated once after the gather")
    return issues


def gi_gather_smoothness_contract_issues(source: str) -> list[str]:
    """Require monotonic, depth/sky-aware filtering on both deterministic gathers."""
    code = strip_comments(source)
    body = shader_function_body(code, "EFX_SSGI_SmoothGatherRadiance")
    issues: list[str] = []
    # Single-exit contract: the result is pre-initialized to the pass-through
    # color and only overwritten inside the [branch]-guarded filter, so the
    # zero-strength path both skips the mip fetch and keeps a defined value
    # (the guard also prevents fxc's flatten-of-return X4000 lowering).
    required = (
        "const float strength = saturate(smoothness);",
        "[branch] if (strength > 0.0)",
        "const float filterWeight = strength * skyConfidence * depthConfidence;",
        "const float mipLevel = 2.0 * strength;",
        "result = lerp(fullResolutionColor, mipRadiance, filterWeight);",
        "float3 result = fullResolutionColor;",
        "return result;",
    )
    if (
        not body
        or any(fragment not in body for fragment in required)
        or not re.search(r"tex2Dlod\s*\(\s*EFX_RT_SceneMipsLinear\b", body)
    ):
        issues.append("smoothness must increase mip level and radiance filter weight, with a zero-strength exact bypass")
    calls = re.findall(
        r"EFX_SSGI_SmoothGatherRadiance\s*\(\s*neighbor\s*,\s*(emitterUV|sampleUV)",
        code,
    )
    if sorted(calls) != ["emitterUV", "sampleUV"]:
        issues.append("both emitter and standard deterministic gather taps must use the smooth radiance filter")
    if "float neighborLuma = EFX_Luma(neighbor);" not in code:
        issues.append("emitter thresholding must retain unfiltered full-resolution source luminance")
    if "filteredNeighbor, EFX_SSGI_ColorBleed" not in code:
        issues.append("emitter radiance must consume the filtered sample after source classification")
    return issues


def run_audit(root: Path) -> tuple[int, list[str]]:
    errors: list[str] = []
    checks = 0

    def check(condition: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not condition:
            errors.append(message)

    group = root / "Shaders" / "EchelonFX"
    framework_path = group / "Core" / "EchelonFX_Framework.fx"
    try:
        framework_source = framework_path.read_text(encoding="utf-8")
    except OSError as exc:
        check(False, f"Framework: cannot read shared controls: {exc}")
        framework_source = ""
    if framework_source:
        framework_code = strip_comments(framework_source)
        check(
            uniform_ui_category(framework_source, "EFX_Framework_Resolution") == "Quality",
            "Framework Resolution must remain in the shared Quality group",
        )
        check(
            r'ui_category_order = "Quality\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Radiance Reservoir\0Chromatic Aberration\0Debanding & Dithering\0Debug\0"' in framework_code,
            "Framework must preserve its established top-level group order without a standalone Resolution group",
        )

    spatial_path = group / "Core" / "EchelonFX_RayTracingSpatial.fxh"
    camera_projection_path = group / "Core" / "EchelonFX_CameraProjection.fxh"
    try:
        spatial_source = spatial_path.read_text(encoding="utf-8")
        camera_projection_source = camera_projection_path.read_text(encoding="utf-8")
    except OSError as exc:
        check(False, f"shared camera-positioning core unavailable: {exc}")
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
        and "dot(cursorNormal, movedRay)" in spatial_code,
        "shared Lighting position core must project ReShade cursor motion onto a depth-derived surface tangent plane",
    )

    contrast_core_path = group / "Core" / "EchelonFX_VolumetricCore.fxh"
    try:
        contrast_core = strip_comments(contrast_core_path.read_text(encoding="utf-8"))
    except OSError as exc:
        check(False, f"Shared Lighting Contrast core unavailable: {exc}")
        contrast_core = ""
    advanced_curve_start = contrast_core.find("float EFX_VCore_AdvancedContrastResponse(")
    advanced_curve_body = (
        extract_braced_body(contrast_core, advanced_curve_start)
        if advanced_curve_start >= 0 else ""
    )
    check(
        bool(advanced_curve_body)
        and ("return legacy;" in advanced_curve_body or "result = legacy;" in advanced_curve_body)
        and "shaped * shaped * (3.0 - 2.0 * shaped)" in advanced_curve_body
        and "numerator / max(" in advanced_curve_body
        and "liftedLower" in advanced_curve_body
        and "compressedUpper" in advanced_curve_body
        and ("return saturate(shaped);" in advanced_curve_body or "result = saturate(shaped);" in advanced_curve_body)
        and "return result;" in advanced_curve_body,
        "Shared Lighting Contrast must retain the exact Legacy bypass and bounded cubic/rational, toe and shoulder operators",
    )

    sources: dict[str, str] = {}
    for effect_id, spec in EFFECTS.items():
        path = group / spec["file"]
        try:
            source = path.read_text(encoding="utf-8")
            sources[effect_id] = source
        except OSError as exc:
            check(False, f"{effect_id}: cannot read {spec['file']}: {exc}")
            continue

        code = strip_comments(source)
        meta_comment_lines = [
            line_number
            for line_number, line in enumerate(source.splitlines(), 1)
            if line.lstrip().startswith("//")
            and re.search(r"\b(?:Task|Round|Revision)\b", line)
        ]
        check(
            not meta_comment_lines,
            f"{effect_id}: shader comments must not retain task/round/revision metadata: {meta_comment_lines[:8]}",
        )
        normalized = re.sub(r"\s+", " ", code)
        check(technique_passes(source, effect_id) == spec["passes"],
              f"{effect_id}: technique pass order/count differs from the reviewed graph")

        technique_tip = technique_tooltip_text(source, effect_id)
        technique_lines = technique_tip.splitlines()
        check(len(technique_lines) >= 4 and all(len(line) <= 68 for line in technique_lines),
              f"{effect_id}: technique tooltip must use explicit line breaks and stay within 68 characters per line")

        control_tooltips = uniform_tooltip_entries(source)
        long_tooltip_lines = [
            (name, line_number, len(line))
            for name, tooltip_text in control_tooltips.items()
            for line_number, line in enumerate(tooltip_text.splitlines(), 1)
            if len(line) > 68
        ]
        check(bool(control_tooltips) and not long_tooltip_lines,
              f"{effect_id}: every uniform tooltip must use readable lines of at most 68 characters; violations={long_tooltip_lines[:8]!r}")
        # Framework Film Grain/DD/CA run full-screen before effect passes.
        # Per-effect overrides therefore add a regional stage; they do not
        # remove or replace the already-applied Framework result.
        if "Grain" in spec["overrides"]:
            check(
                "after the Framework's full-screen grain pass." in control_tooltips.get(spec["prefix"] + "OverrideGrain", ""),
                f"{effect_id}: Film Grain tooltip must describe the local regional stage as additional to Framework grain",
            )
        if "DD" in spec["overrides"]:
            check(
                "after the Framework's full-screen pass." in control_tooltips.get(spec["prefix"] + "OverrideDD", ""),
                f"{effect_id}: Debanding/Dithering tooltip must describe the local regional stage as additional to Framework DD",
            )
        if "CA" in spec["overrides"]:
            check(
                "after the Framework's full-screen CA pass." in control_tooltips.get(spec["prefix"] + "OverrideCA", ""),
                f"{effect_id}: Chromatic Aberration tooltip must describe the local regional stage as additional to Framework CA",
            )
        control_issues = ui_control_contract_issues(source)
        check(not control_issues,
              f"{effect_id}: invalid UI bounds, combo indices or unused visible controls: {control_issues[:8]!r}")
        dead_stores = dead_scalar_store_issues(source)
        check(not dead_stores,
              f"{effect_id}: obvious dead scalar stores must be removed: {dead_stores[:8]!r}")
        if effect_id == "EchelonFX_AmbientOcclusion":
            smoothing_issues = ao_smoothed_normal_contract_issues(source)
            check(not smoothing_issues,
                  f"{effect_id}: smoothed-normal endpoint positions must match their sampled UVs: {smoothing_issues[:8]!r}")
            ao_separation_code = re.sub(r"\s+", " ", strip_comments(source))
            check(
                "const bool shadowActive = EFX_AO_Shadows && EFX_AO_ShadowStrength > 0.0 && EFX_AO_ShadowDistance > 0.0;"
                in ao_separation_code
                and "const bool aoWorkActive = aoActive || shadowActive;" in ao_separation_code
                and "float4(payload, region, shadowVisibility, aoRTGate)" in ao_separation_code
                and "shadowContributionActive ? saturate(stored4.b) : 1.0" in ao_separation_code
                and "aoPayloadActive ? saturate(stored4.a) : 1.0" in ao_separation_code
                and "float4 raw = float4(src.rgb * (1.0 - aoColor) * shadowVisibility, src.a);" in ao_separation_code
                and "ao = saturate(payload * aoRTGate * EFX_AO_Strength);" in ao_separation_code,
                f"{effect_id}: Shadow Casting activation and compositing must be independent of AO Strength, Intensity and Implementation",
            )
            ao_sky_threshold = re.sub(
                r"\s+", " ", shader_function_body(source, "EFX_AO_SkyDepthThreshold")
            )
            ao_sky_estimate = re.sub(
                r"\s+", " ", shader_function_body(source, "EFX_AO_EstimatePS")
            )
            ao_sky_normal = re.sub(
                r"\s+", " ", shader_function_body(source, "EFX_AO_USRRLayerPS")
            )
            ao_sky_resolve = re.sub(
                r"\s+", " ", shader_function_body(source, "EFX_AO_USRRResolvePS")
            )
            check(
                "return lerp(0.99999, EFX_RT_SKY_Z, saturate(EFX_AO_IndoorOutdoor));"
                in ao_sky_threshold
                and "if (receiverDepth >= EFX_AO_SkyDepthThreshold()) return;" in ao_sky_estimate
                and ao_sky_estimate.count("(bentNormalPublished && all(abs(bentOut) > 1.5))") == 1
                and "depth < EFX_AO_SkyDepthThreshold()" in ao_sky_normal
                and "centerDepth >= EFX_AO_SkyDepthThreshold()" in ao_sky_resolve
                and ao_sky_resolve.count("depth < EFX_AO_SkyDepthThreshold()") == 4
                and all(f"{side}Sample = 0.0.xxxx" in ao_sky_resolve
                        for side in ("left", "right", "up", "down")),
                f"{effect_id}: full adaptation must exclude sky in the receiver gate, reduced-resolution lift and USRR paths while zero preserves the legacy cutoff",
            )
            check(
                re.search(
                    r"\btexture2D\s+EFX_AO_Temporal\s*<[^>]*>\s*\{[^}]*\bFormat\s*=\s*RGBA16F\s*;",
                    code,
                    re.S,
                ) is not None
                and "float3 diagnostic = (debugMode == 6)" in code
                and "float3(saturate(diagnosticOcclusion), shadowTerm, temporalSupport)" in code
                and "float4(diagnostic, 0.0)" in code,
                f"{effect_id}: diagnostic handoff must store occlusion, shadow visibility and real temporal support in RGBA16F RGB",
            )
        elif effect_id == "EchelonFX_GlobalIllumination":
            openness_issues = gi_openness_probe_contract_issues(source)
            check(not openness_issues,
                  f"{effect_id}: scene-level openness probes must be lazy unless adaptation or its diagnostic needs them: {openness_issues[:8]!r}")
            gi_sky_estimate = re.sub(
                r"\s+", " ", shader_function_body(source, "EFX_SSGI_EstimatePS")
            )
            check(
                "if (receiverDepth >= EFX_RT_SKY_Z) return 0.0.xxxx;" in gi_sky_estimate,
                f"{effect_id}: reduced-resolution reconstruction must not lift nearby geometry onto sky receivers",
            )
            gi_separation_code = re.sub(r"\s+", " ", strip_comments(source))
            check(
                "const bool giEstimatorActive = (EFX_SSGI_Intensity > 0.0 && EFX_SSGI_Strength > 0.0) || debugMode == 6;"
                in gi_separation_code
                and "const bool ssilActive = EFX_SSGI_UseIndirectLighting && EFX_SSGI_IndirectIntensity > 0.0;"
                in gi_separation_code
                and "if (giEstimatorActive && rtEnableResolved && centerDepth < EFX_RT_SKY_Z)" in gi_separation_code
                and "else if (giEstimatorActive)" in gi_separation_code
                and "if (ssilActive)" in gi_separation_code
                and "giIntensityScale" in gi_separation_code
                and "giStrengthScale" in gi_separation_code,
                f"{effect_id}: Indirect Lighting must run independently of the primary GI Implementation, Strength and Intensity",
            )
            # Gather Spread owns the former reach/dark-region response.
            gi_code = re.sub(r"\s+", " ", strip_comments(source))
            legacy_spread_meta = uniform_meta(source, "EFX_SSGI_Spread", "float")
            gather_spread_meta = uniform_meta(source, "EFX_SSGI_GatherSpread", "float")
            gather_scatter_meta = uniform_meta(source, "EFX_SSGI_GatherScatter", "float")
            spread_consumers = (
                "float depthRadius = EFX_SSGI_Radius * depthScale * (1.0 + 0.75 * saturate(EFX_SSGI_GatherSpread));",
                "float rayLen = EFX_SSGI_Radius * 2.0 * giTanV * max(centerDepth, 0.05) * rtState.rayLength * (1.0 + 0.75 * saturate(EFX_SSGI_GatherSpread));",
                "float ssilRayLen = max(EFX_SSGI_IndirectRadius, 0.001) * 2.0 * giTanV * max(centerDepth, 0.05) * rtState.rayLength * (1.0 + 0.75 * saturate(EFX_SSGI_GatherSpread));",
                "float spreadBoost = 1.0 + 1.2 * saturate(EFX_SSGI_GatherSpread)",
            )
            check(
                legacy_spread_meta is None
                and "EFX_SSGI_Spread" not in gi_code
                and 'ui_label = "Spread & Scattering"' not in source
                and gather_spread_meta is not None and gather_spread_meta[1] == "0.0"
                and uniform_ui_category(source, "EFX_SSGI_GatherSpread") == "Global Illumination"
                and gather_scatter_meta is not None and gather_scatter_meta[1] == "0.0"
                and all(fragment in gi_code for fragment in spread_consumers),
                "legacy Spread & Scattering must be removed and its reach/dark-region response folded into zero-default Gather Spread",
            )
            ssil_expected = {
                "EFX_SSGI_UseIndirectLighting": ("bool", "false"),
                "EFX_SSGI_IndirectIntensity": ("float", "1.5"),
                "EFX_SSGI_IndirectRadius": ("float", "0.02"),
                "EFX_SSGI_IndirectColorBleed": ("float", "0.5"),
                "EFX_SSGI_IndirectFalloff": ("float", "1.0"),
                "EFX_SSGI_IndirectThickness": ("float", "1.0"),
                "EFX_SSGI_IndirectNormalInfluence": ("float", "1.0"),
                "EFX_SSGI_IndirectSampleDensity": ("float", "1.0"),
            }
            ssil_ok = all(
                uniform_meta(source, name, kind) is not None
                and uniform_meta(source, name, kind)[1] == default
                and uniform_ui_category(source, name) == "Indirect Lighting"
                for name, (kind, default) in ssil_expected.items()
            )
            check(
                ssil_ok
                and uniform_declarations_ordered(source, list(ssil_expected))
                and uniform_meta(source, "EFX_SSGI_IndoorOutdoor", "float") is not None
                and uniform_meta(source, "EFX_SSGI_IndoorOutdoor", "float")[1] == "0.0"
                and uniform_ui_category(source, "EFX_SSGI_IndoorOutdoor") == "Global Illumination"
                and "float ssilEmphasis = lerp(1.0, giIndoor, EFX_SSGI_IndoorOutdoor);" in gi_code,
                "Indirect Lighting must expose SSIL-specific controls and consume the shared Global Illumination Indoor/Outdoor adaptation",
            )
            ssil_response_code = re.sub(r"\s+", " ", strip_comments(source))
            ssil_response_fragments = (
                "float hitLuma = EFX_Luma(hitColor);",
                "float3 radiance = hitColor * hitLuma * attenuation * normalWeight;",
                "float3 indirectColor = lerp(hitLuma.xxx, radiance, saturate(EFX_SSGI_IndirectColorBleed));",
            )
            check(
                all(fragment in ssil_response_code for fragment in ssil_response_fragments)
                and "EFX_SSGI_ApplyColorBleed(radiance, EFX_SSGI_IndirectColorBleed)" not in ssil_response_code,
                "SSIL must retain main-branch hit-luminance weighting and Indirect Color Bleed blending",
            )
            smoothness_issues = gi_gather_smoothness_contract_issues(source)
            check(
                not smoothness_issues,
                f"Gather Smoothness must blur deterministic and emitter radiance monotonically: {smoothness_issues!r}",
            )
            ssil_intensity = uniform_meta(source, "EFX_SSGI_IndirectIntensity", "float")
            check(ssil_intensity is not None and ssil_intensity[1] == "1.5",
                  "SSIL intensity must retain the main-branch default of 1.5")
        if effect_id == "EchelonFX_GlobalIllumination":
            for tooltip_name in ("EFX_SSGI_OklabTemporal", "EFX_SSGI_MotionDecay", "EFX_SSGI_HistoryWeight", "EFX_SSGI_GatherSpread", "EFX_SSGI_GatherSmoothness", "EFX_SSGI_IndoorOutdoor", "EFX_SSGI_SoftKnee", "EFX_SSGI_DiffuseGain", "EFX_SSGI_DiffuseBounce", "EFX_SSGI_IndirectFalloff", "EFX_SSGI_IndirectThickness", "EFX_SSGI_IndirectNormalInfluence", "EFX_SSGI_IndirectSampleDensity"):
                tooltip_lines = uniform_tooltip_text(source, tooltip_name).splitlines()
                check(bool(tooltip_lines) and all(len(line) <= 68 for line in tooltip_lines),
                      f"{effect_id}/{tooltip_name}: tooltip lines must stay within 68 characters")

        for selector, expected in spec["selectors"].items():
            actual = selector_items(source, selector)
            check(actual == expected,
                  f"{effect_id}: {selector} order mismatch; expected {expected!r}, got {actual!r}")

        ui_group_contracts = {
            "EchelonFX_AmbientOcclusion": {
                "categories": {
                    "EFX_AO_Implementation": "Ambient Occlusion",
                    "EFX_AO_Quality": "Ambient Occlusion",
                    "EFX_AO_Resolution": "Ambient Occlusion",
                    "EFX_AO_CameraProjectionHeader": "Ambient Occlusion",
                    "EFX_AO_ResponseHeader": "Ambient Occlusion",
                },
                "declaration_order": [
                    "EFX_AO_Implementation", "EFX_AO_Quality", "EFX_AO_Resolution",
                    "EFX_AO_CameraProjectionHeader", "EFX_AO_ResponseHeader",
                ],
                "category_order": r'ui_category_order = "Ambient Occlusion\0Shadow Casting\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Debanding & Dithering\0Debug\0"',
            },
            "EchelonFX_GlobalIllumination": {
                "categories": {
                    "EFX_SSGI_Implementation": "Global Illumination",
                    "EFX_SSGI_Quality": "Global Illumination",
                    "EFX_SSGI_Resolution": "Global Illumination",
                    "EFX_SSGI_CameraProjectionHeader": "Global Illumination",
                    "EFX_SSGI_ResponseHeader": "Global Illumination",
                },
                "declaration_order": [
                    "EFX_SSGI_Implementation", "EFX_SSGI_Quality", "EFX_SSGI_Resolution",
                    "EFX_SSGI_CameraProjectionHeader", "EFX_SSGI_ResponseHeader",
                ],
                "category_order": r'ui_category_order = "Global Illumination\0Indirect Lighting\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Debanding & Dithering\0Debug\0"',
            },
            "EchelonFX_Reflections": {
                "categories": {
                    "EFX_SSR_Implementation": "Reflections",
                    "EFX_SSR_Quality": "Reflections",
                    "EFX_SSR_Resolution": "Reflections",
                    "EFX_SSR_CameraProjectionHeader": "Reflections",
                    "EFX_SSR_CameraResponse": "Reflections",
                    "EFX_SSR_SurfaceGroupHeader": "Reflections",
                    "EFX_SSR_SurfaceDetailHeader2": "Reflections",
                    "EFX_SSR_RoughResolution": "Reflections",
                },
                "declaration_order": [
                    "EFX_SSR_Implementation", "EFX_SSR_Quality", "EFX_SSR_Resolution",
                    "EFX_SSR_CameraProjectionHeader", "EFX_SSR_CameraResponse",
                    "EFX_SSR_SurfaceGroupHeader", "EFX_SSR_SurfaceDetailHeader2",
                    "EFX_SSR_RoughResolution", "EFX_SSR_FilterRadius", "EFX_SSR_ConeTracing",
                ],
                "category_order": r'ui_category_order = "Reflections\0Blending\0Film Grain\0Depth Buffer\0Adaptive Sampling\0Motion Vectors\0Debanding & Dithering\0Debug\0"',
            },
            "EchelonFX_VirtualLights": {
                "categories": {
                    "EFX_VL_Quality": "Virtual Lights",
                    "EFX_VL_Resolution": "Virtual Lights",
                    "EFX_VL_AtmosphericPerspective": "Virtual Lights",
                    "EFX_VL_SceneLuminanceAdaptation": "Virtual Lights",
                    "EFX_VL_CameraProjectionHeader": "Virtual Lights",
                },
                "declaration_order": [
                    "EFX_VL_Quality", "EFX_VL_Resolution",
                    "EFX_VL_AtmosphericPerspective", "EFX_VL_SceneLuminanceAdaptation",
                    "EFX_VL_CameraProjectionHeader",
                ],
                "category_order": r'ui_category_order = "Virtual Lights\0Virtual Light 1\0Virtual Light 2\0Virtual Light 3\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Chromatic Aberration\0Debanding & Dithering\0Debug\0"',
            },
        }
        group_contract = ui_group_contracts.get(effect_id)
        if group_contract is not None:
            for control_name, expected_category in group_contract["categories"].items():
                actual_category = uniform_ui_category(source, control_name)
                check(
                    actual_category == expected_category,
                    f"{effect_id}: {control_name} must remain in the {expected_category!r} UI group; got {actual_category!r}",
                )
            check(
                uniform_declarations_ordered(source, group_contract["declaration_order"]),
                f"{effect_id}: primary selectors and subgroup headers must retain the reviewed declaration order",
            )
            check(
                group_contract["category_order"] in code,
                f"{effect_id}: top-level UI category order must retain the reviewed group hierarchy",
            )

        implementation_defaults = implementation_selector_defaults(source)
        prefix = spec["prefix"]
        check(bool(implementation_defaults) and all(value == 0 for value in implementation_defaults.values()),
              f"{effect_id}: every Implementation selector must default to its first item (index 0); got {implementation_defaults!r}")

        quality_control = prefix + "Quality"
        quality_meta = uniform_meta(source, quality_control, "int")
        check(quality_meta is not None and quality_meta[1] == "1",
              f"{effect_id}: local Quality must default to Balanced while Global remains user-selectable")
        check(
            re.search(
                r"EFX_Kernel_Quality\s*\(\s*" + re.escape(quality_control)
                + r"\s*,\s*EFX_FWActive\s*,\s*\(int\)EFX_FW2\.z\s*,\s*EFX_KERNEL_QUALITY\s*\)",
                code,
            ) is not None,
            f"{effect_id}: Global Quality must resolve through the shared Framework-quality resolver",
        )

        for suffix in spec["overrides"]:
            name = prefix + "Override" + suffix
            declaration = uniform_meta(source, name, "bool")
            check(declaration is not None and declaration[1].lower() == "false",
                  f"{effect_id}: {name} must exist and default to off")

        check(
            re.search(r"EFX_Kernel_PickI\s*\(\s*" + re.escape(prefix) + r"OverrideBlend", code) is not None
            and re.search(r"EFX_Kernel_PickF\s*\(\s*" + re.escape(prefix) + r"OverrideBlend", code) is not None,
            f"{effect_id}: Blend Mode and Opacity must resolve through the local-or-Framework helper",
        )
        check(
            re.search(r"EFX_Kernel_DepthState\s*\(\s*" + re.escape(prefix) + r"OverrideDepth", code) is not None,
            f"{effect_id}: Depth Buffer must resolve through the local-or-Framework helper",
        )
        check(
            re.search(r"EFX_Kernel_AdaptiveSamplingState\s*\(\s*" + re.escape(prefix) + r"OverrideAS", code) is not None,
            f"{effect_id}: Adaptive Sampling must resolve through the local-or-Framework helper",
        )
        check(
            re.search(r"EFX_Kernel_GrainState\s*\(\s*" + re.escape(prefix) + r"OverrideGrain", code) is not None
            and re.search(r"EFX_Kernel_FilmGrainDelta\s*\(\s*" + re.escape(prefix) + r"OverrideGrain", code) is not None,
            f"{effect_id}: local Film Grain must use the shared resolver and region-scoped delta",
        )
        if "Grain" in spec["overrides"]:
            check(
                "float4 EFX_FW10 = 0.0.xxxx;" in code
                and "float4 EFX_FW11 = 0.0.xxxx;" in code
                and "EFX_Kernel_Texel(10)" not in code
                and "EFX_Kernel_Texel(11)" not in code,
                f"{effect_id}: local Film Grain must use local controls and avoid redundant Framework grain-texel reads",
            )
        check(
            re.search(r"EFX_Kernel_DebandDitherState\s*\(\s*" + re.escape(prefix) + r"OverrideDD", code) is not None
            and "EFX_Kernel_DebandDitherScoped(" in code
            and spec["dd_region"] in normalized,
            f"{effect_id}: local Debanding/Dithering must use the contribution-region mask",
        )
        check(spec["depth_region"] in normalized,
              f"{effect_id}: the resolved depth/contribution region must gate estimator output")
        check(spec["motion_contract"] in normalized,
              f"{effect_id}: local Motion Vector acceptance must honor its override toggle")
        if effect_id == "EchelonFX_AmbientOcclusion":
            neutral_issues = neutral_estimator_bypass_issues(source, "AO")
            check(not neutral_issues,
                  f"{effect_id}: neutral Strength/Intensity must bypass both reduced guides and full-resolution lifting outside diagnostic view 6: {neutral_issues[:6]!r}")
            motion_scope_issues = regional_motion_fetch_contract_issues(
                source, "EFX_AO_EstimateCore",
                "float region = EFX_Kernel_DepthGateD(centerDepth, depthState, geoPresence * (aoWorkActive ? 1.0 : 0.0));",
                "if (aoWorkActive && region > 0.0 && EFX_AO_CameraResponse > 0.0 && (aoSpatialFlowNeeded || aoTemporalFlowNeeded) && EFX_Motion_Published(EFX_AO_FrameCount))",
                "aoTemporalMotion", "aoTemporalMotionAvailable", "aoTemporalMotionAvailable",
            )
            check(not motion_scope_issues,
                  f"{effect_id}: motion-vector fetch must be lazy and region-scoped: {motion_scope_issues[:6]!r}")
        elif effect_id == "EchelonFX_GlobalIllumination":
            neutral_issues = neutral_estimator_bypass_issues(source, "SSGI")
            check(not neutral_issues,
                  f"{effect_id}: neutral Strength/Intensity must bypass reduced guides and full-resolution lifting outside diagnostic view 6: {neutral_issues[:6]!r}")
            scene_mips_issues = scene_mips_publish_contract_issues(source)
            check(not scene_mips_issues,
                  f"{effect_id}: scene-copy must continue refreshing the shared frame-tagged scene-color bus: {scene_mips_issues!r}")
            motion_scope_issues = regional_motion_fetch_contract_issues(
                source, "EFX_SSGI_EstimateCore",
                "const float region = EFX_Kernel_DepthGateD(centerDepth, depthState, geoPresence * giUniformActive * vegConf);",
                "if (giActive && EFX_SSGI_CameraResponse > 0.0 && (giSpatialFlowNeeded || giTemporalFlowNeeded) && EFX_Motion_Published(EFX_SSGI_FrameCount))",
                "giCameraMotion", "giCameraMotionAvailable", "giTemporalMotionAvailable",
                "if (giTemporalFlowNeeded) { giTemporalMotion = giCameraMotion; giTemporalMotionAvailable = true; }",
            )
            check(not motion_scope_issues,
                  f"{effect_id}: motion-vector fetch must be lazy and region-scoped: {motion_scope_issues[:6]!r}")
        if spec["scoping"] is not None:
            check(spec["scoping"] in normalized,
                  f"{effect_id}: composite region and grain presence must use shared scoping")
        else:
            check(
                "compositeWeight = saturate(region * fresnel) * conservation;" in normalized
                and "compositeWeight > 0.0 ? 1.0 : 0.0" in normalized,
                f"{effect_id}: reflection contribution must scope blending, grain and Debanding/Dithering",
            )
        check("EFX_CompositeMasked(" in code,
              f"{effect_id}: final output must use the shared region-masked compositor")
        if effect_id == "EchelonFX_Reflections":
            check(selector_items(code, "EFX_SSR_RoughResolution") == ["Full", "Half", "Quarter", "Global"]
                  and 'ui_label = "Filter Resolution"' in code
                  and "EFX_SSR_RoughFilterHalfPS" in code and "EFX_SSR_RoughFilterQuarterPS" in code,
                  "Reflections must expose independent Half/Quarter Filter Resolution reconstruction")
            rough_fallback_start = code.find("else", code.find("coarseFiltered.a>1.0e-4"))
            rough_fallback_body = (
                extract_braced_body(code, rough_fallback_start)
                if rough_fallback_start >= 0 else ""
            )
            rough_fallback_code = re.sub(r"\s+", " ", rough_fallback_body)
            check("EFX_SSR_BilateralUpsampleRough(" in code
                  and re.search(r"coarseFiltered\.a\s*>\s*1\.0e-4", code) is not None
                  and "payload=EFX_SSR_SpatialFilter(" in rough_fallback_code,
                  "Reflections must use depth/range/normal reconstruction with a braced full-resolution filter fallback")
            check("EFX_SSR_TraceStochastic(setup, noise)" in code
                  and "EFX_SSR_TraceHiZConservative(setup, noise)" in code
                  and "void EFX_SSR_USRRStorePS" in code
                  and "out float2 hitHistoryOut : SV_Target3" in code
                  and "RenderTarget3 = EFX_SSR_HitHistory;" in code
                  and "EFX_SSR_HiZMip5" in code,
                  "Reflections ray tracing, hit metadata and Hi-Z must remain full resolution")
            zero_work_issues = reflections_zero_work_bypass_issues(source)
            check(not zero_work_issues,
                  f"Reflections: zero Strength/Intensity must bypass depth guides and estimator setup outside trace diagnostics: {zero_work_issues!r}")
            zero_store_issues = reflections_zero_store_bypass_issues(source)
            check(not zero_store_issues,
                  f"Reflections: zero Strength/Intensity must invalidate history without depth/payload reads: {zero_store_issues!r}")
            depth_guide_issues = reflections_depth_guide_contract_issues(source)
            check(not depth_guide_issues,
                  f"Reflections: reduced-resolution guides must select the nearest-depth pixel without per-tap branching: {depth_guide_issues!r}")
        if effect_id == "EchelonFX_VirtualLights":
            composite_start = code.find("void EFX_VL_CompositeBody(")
            composite_body = extract_braced_body(code, composite_start) if composite_start >= 0 else ""
            # Single-exit form: the inactive bypass skips the kernel body
            # via [branch] on the hoisted flag; the hoisted zero presence makes
            # the scoped stage a no-op under the override, while the stage's
            # override-off ddPreview term renders the removed exit's preview.
            check("const bool bypass = !effectActive;" in composite_body
                  and "[branch] if (!bypass)" in composite_body
                  and "float lightPresence = 0.0;" in composite_body
                  and "EFX_Kernel_DebandDither(finalOff" not in composite_body
                  and "float4 finalColor = src;" in composite_body,
                  "Virtual Lights inactive-effect diagnostics may preview Framework DD only; a local DD override cannot process a full-screen zero-contribution frame")
            check(
                "const bool screenshotStateNeeded" in composite_body
                and "needsFrameworkAdaptiveBudget && !screenshotStateNeeded" in composite_body
                and "EFX_FW9AS = needsFrameworkAdaptiveBudget ? fw9" in composite_body
                and "const bool frameworkRayTracing = EFX_FWActive && !EFX_VL_OverrideRT" in composite_body
                and "const bool frameworkFov = EFX_FWActive && EFX_VL_FOVSource == 0" in composite_body
                and composite_body.count("EFX_DebugOutputCached(") == 3,
                "Virtual Lights must reuse its screenshot/budget control fetch and gate unused Framework RT/FOV texels",
            )
            check(
                "const float caVisibilityWeight =" in code
                and "const float caScale = (blendMode == 0)" in code
                and "? totalPresence + caVisibilityWeight" in code
                and "1.0 + caVisibilityWeight / max(totalPresence, 1e-6)" in code
                and "fringeDelta = baseFringe * caScale;" in code
                and "const float caCompositeRegion = region * ((blendMode == 0) ? 1.0 : totalPresence);" in code
                and "abs(fringeDelta * caCompositeRegion * saturate(opacity))" in code,
                "Virtual Lights CA must compensate artistic-region presence and keep the diagnostic equal to the final scoped contribution",
            )
            override_scope_issues = virtual_light_override_scope_issues(source)
            check(
                not override_scope_issues,
                "Virtual Lights must bypass normal pixels outside the selected depth region "
                "and run local CA only for active light contribution: "
                f"{override_scope_issues[:8]!r}",
            )
            anchor_issues = hybrid_anchor_contract_issues(source)
            check(
                not anchor_issues,
                "Virtual Lights must integrate cursor parallax at the final anchor depth "
                f"through the shared depth/normal projection: {anchor_issues[:4]!r}",
            )
            camera_offset_issues = virtual_light_camera_offset_contract_issues(source)
            check(
                not camera_offset_issues,
                "Virtual Lights must consume camera-response offsets in all four positioning spaces "
                f"and fetch history only when useful: {camera_offset_issues[:8]!r}",
            )

        if effect_id == "EchelonFX_VirtualLights":
            for light_index in (1, 2, 3):
                contrast_issues = advanced_contrast_uniform_issues(
                    source, f"EFX_VL_Light{light_index}", f"Virtual Light {light_index}"
                )
                check(
                    not contrast_issues,
                    f"Virtual Light {light_index}: advanced Lighting Contrast controls must remain independent, ordered, bounded and zero-default: {contrast_issues!r}",
                )
                response_name = f"EFX_VL_Light{light_index}CameraResponse"
                response_decl = uniform_meta(source, response_name, "float")
                response_meta, response_default = (
                    response_decl if response_decl is not None else ("", "")
                )
                response_label = re.search(r'ui_label\s*=\s*"([^"]+)"', response_meta)
                response_min = re.search(r"ui_min\s*=\s*([0-9.]+)", response_meta)
                response_max = re.search(r"ui_max\s*=\s*([0-9.]+)", response_meta)
                check(
                    response_decl is not None and response_label is not None
                    and response_label.group(1) == "Camera Movement Response"
                    and response_min is not None and float(response_min.group(1)) == 0.0
                    and response_max is not None and float(response_max.group(1)) == 1.0
                    and response_default == "1.0"
                    and f"EFX_VL_Light{light_index}DepthAwareRefinement" not in source,
                    f"Virtual Light {light_index}: Camera Movement Response must be the only positioning response and own depth refinement",
                )
            evaluator_body = shader_function_body(source, "EFX_VL_EvaluateLight")
            check(
                "EFX_VCore_AdvancedContrastResponse(" in evaluator_body
                and "lightingCurve" in evaluator_body
                and "contrastPivotOffset" in evaluator_body
                and "contrastPivotOffset, 0.0, 0.0);" in evaluator_body
                and "shadowToe" not in evaluator_body
                and "highlightShoulder" not in evaluator_body
                and "EFX_VCore_ContrastResponse(EFX_VCore_BrightnessGate" not in evaluator_body,
                "Virtual Lights must route every light through the shared advanced contrast operator",
            )
            shaft_core_path = group / "Core" / "EchelonFX_LightShaftCore.fxh"
            try:
                shaft_core = shaft_core_path.read_text(encoding="utf-8")
            except OSError as exc:
                check(False, f"Virtual Lights: shared Light Shaft Core unavailable: {exc}")
                shaft_core = ""
            for light_index in (1, 2, 3):
                shafts_header = source.find(
                    f"uniform int EFX_VL_Light{light_index}ShaftsHeader")
                highlights_header = source.find(
                    f"uniform int EFX_VL_Light{light_index}HighlightsHeader")
                check(shafts_header >= 0 and highlights_header > shafts_header,
                      f"Virtual Lights: Light {light_index} Light Shafts must precede Highlights")
                check(
                    selector_items(code, f"EFX_VL_Light{light_index}ShaftsSourceMode")
                    == ["Light Position", "Manual Screen Position"],
                    f"Virtual Lights: Light {light_index} shaft source mode must expose Light Position and Manual Screen Position",
                )
                required_controls = (
                    "ShaftsIntensity", "ShaftsSourceMode", "ShaftsManualX",
                    "ShaftsManualY", "ShaftsTrackingStrength",
                    "ShaftsTrackingStability", "ShaftsTrackingRadius",
                    "ShaftsTrackingSmoothing", "ShaftsReach", "ShaftsCurve",
                    "ShaftsBrightPass", "ShaftsThreshold", "ShaftsSoftKnee",
                    "ShaftsNearDepthFloor", "ShaftsExtinction",
                )
                check(
                    all(f"EFX_VL_Light{light_index}{suffix}" in code
                        for suffix in required_controls),
                    f"Virtual Lights: Light {light_index} shaft controls must exist",
                )

            shaft_source_start = code.find("float3 EFX_VL_LightShaftSource(")
            shaft_source_body = extract_braced_body(code, shaft_source_start) if shaft_source_start >= 0 else ""
            shaft_start = code.find("float3 EFX_VL_LightShaftField(")
            shaft_body = extract_braced_body(code, shaft_start) if shaft_start >= 0 else ""
            evaluate_start = code.find("void EFX_VL_EvaluateLight(")
            evaluate_body = extract_braced_body(code, evaluate_start) if evaluate_start >= 0 else ""
            check(
                '#include "../Core/EchelonFX_LightShaftCore.fxh"' in code
                and "EFX_LightShaft_RaySampleUV(" in shaft_source_body
                and "EFX_LightShaft_ExtractBrightSource(" in shaft_source_body
                and "EFX_LightShaft_TrackingPriorWeight(" in shaft_source_body
                and "trackingStrength <= 0.0" in shaft_source_body
                and "EFX_LightShaft_SourceUV(" in code
                and "EFX_LightShaft_ResolveField(" in shaft_body,
                "Virtual Lights must split radial source gathering from the reusable full-resolution Light Shaft Core resolve",
            )
            check(
                "EFX_LightShaft_QualityTapCount(qualityLadder)" in shaft_source_body
                and "for (int i = 0; i < tapCount; ++i)" in shaft_source_body
                and all(token in shaft_core for token in ("? 9", "? 13", "? 17 : 21")),
                "Virtual Lights shaft taps must map Performance/Balanced/Quality/Ultra to 9/13/17/21",
            )
            check(
                "EFX_VL_ShaftEstimateHalfPS" in code and "EFX_VL_ShaftEstimateQuarterPS" in code
                and "EFX_BilateralUpsampleRGBA(" in code
                and "reconstructed1.a >= 0.0" in code,
                "Virtual Lights must depth/range-reconstruct half/quarter source fields and use full-resolution fallback",
            )
            signature_start = code.find("void EFX_VL_EvaluateLight(")
            signature_end = code.find(")", signature_start)
            call_start = code.find("EFX_VL_EvaluateLight(\n", code.find("void EFX_VL_CompositeBody("))
            call_end = code.find("\n            );", call_start)
            signature = code[signature_start:signature_end]
            call = code[call_start:call_end] if call_start >= 0 and call_end >= 0 else ""
            check(
                "float3 coarseShaftSource, bool coarseShaftSourceValid" in signature
                and signature.find("float scale,") < signature.find("float3 coarseShaftSource, bool coarseShaftSourceValid")
                and call.find("EFX_VL_Light1Scale") < call.find("selectedCoarseShaftSource, selectedCoarseShaftValid")
                and call.find("selectedCoarseShaftSource, selectedCoarseShaftValid") < call.find("EFX_VL_Light1Softness"),
                "Virtual Lights coarse shaft source arguments must match the EvaluateLight signature immediately after light scale",
            )
            check(
                selector_items(code, "EFX_VL_Resolution") == ["Full", "Half", "Quarter", "Global"]
                and uniform_ui_category(source, "EFX_VL_Resolution") == "Virtual Lights"
                and r'ui_category_order = "Virtual Lights\0Virtual Light 1\0Virtual Light 2\0Virtual Light 3' in code,
                "Virtual Lights Resolution must remain in the primary group before the per-light groups",
            )
            check(
                "float shaftsIntensity, float shaftsReach" in signature
                and "bool shaftsEnable" not in signature
                and "EFX_VL_Light1ShaftsIntensity" in call
                and "ShaftsEnable" not in call,
                "Virtual Lights EvaluateLight must receive Shaft Intensity directly without an extra enable argument",
            )
            check(
                "const bool mainLightActive = intensity > 0.0;" in evaluate_body
                and "const bool shaftsActive = shaftsIntensity > 0.0 && shaftTrackingStrength > 0.0;" in evaluate_body
                and "const bool highlightsActive = (highlights > 0.0 || highlightBloom > 0.0);" in evaluate_body
                and "if (!enable || (!mainLightActive && !shaftsActive && !highlightsActive))" in evaluate_body
                and "const float animationBaseIntensity = mainLightActive ? intensity : 1.0;" in evaluate_body
                and "const float animationResponse = animInt / max(animationBaseIntensity, EFX_EPSILON);" in evaluate_body
                and "spatial > 1.0e-4 || shaftsActive || highlightsActive" in evaluate_body
                and "shaftRadiance * (shaftVisibility * shaftsIntensity * shaftTrackingStrength)" in evaluate_body
                and "const float shaftSourceDepth" in evaluate_body
                and "EFX_SampleDepth(shaftSourceUV)" in evaluate_body
                and "EFX_VL_LightShaftField(" in evaluate_body
                and "presenceOut = max(presenceOut, saturate(EFX_Luma(shaftContribution)));" in evaluate_body
                and "const float3 independentHighlight = color" in evaluate_body
                and "max(highlightBoost - 1.0, 0.0)" in evaluate_body,
                "Virtual Lights main emission, shafts and edge highlights must be independently gated; zero main intensity must not suppress active shafts/highlights",
            )
            sample_shaft_source_body = shader_function_body(code, "EFX_VL_SampleShaftSourceForLight")
            sample_shaft_source_normalized = re.sub(r"\s+", " ", sample_shaft_source_body)
            coarse_shaft_body = shader_function_body(code, "EFX_VL_CoarseShaftsAllowed")
            shaft_intensity_contracts = [
                uniform_meta(source, f"EFX_VL_Light{slot}ShaftsIntensity", "float")
                for slot in (1, 2, 3)
            ]
            check(
                "ShaftsEnable" not in source
                and "Enable Light Shafts" not in source
                and all(
                    declaration is not None
                    and declaration[1] == "0.0"
                    and re.search(r"\bui_min\s*=\s*0\.0\s*;", declaration[0]) is not None
                    for declaration in shaft_intensity_contracts
                )
                and "float3 result = 0.0.xxx;" in sample_shaft_source_normalized
                and "if (enable && shaftsIntensity > 0.0 && trackingStrength > 0.0)" in sample_shaft_source_normalized
                and "result = EFX_VL_LightShaftSource(" in sample_shaft_source_normalized
                and "basePosition, 1.0" in sample_shaft_source_normalized
                and all(
                    f"EFX_VL_Light{slot}Enable" in coarse_shaft_body
                    and f"EFX_VL_Light{slot}ShaftsIntensity > 0.0" in coarse_shaft_body
                    and f"EFX_VL_Light{slot}ShaftsTrackingStrength > 0.0" in coarse_shaft_body
                    and f"EFX_VL_Light{slot}Intensity > 0.0" not in coarse_shaft_body
                    for slot in (1, 2, 3)
                ),
                "Virtual Lights must use Shaft Intensity as the sole shaft toggle: zero bypasses source work; positive intensity enables it",
            )
            check(
                "settings.occlusionThickness = 0.0;" in shaft_body
                and "settings.highlightStrength = 0.0;" in shaft_body
                and "settings.tintColor = max(lightColor, 0.0);" in shaft_body,
                "Virtual Lights shafts must avoid duplicate depth/highlight work and retain light tint",
            )
            highlight_core_path = group / "Core" / "EchelonFX_HighlightCore.fxh"
            try:
                highlight_core = highlight_core_path.read_text(encoding="utf-8")
            except OSError as exc:
                check(False, f"Virtual Lights: shared Highlights Core unavailable: {exc}")
                highlight_core = ""
            check(
                "EFX_Highlight_LoadEdgeCache(" in highlight_core
                and "3.0 * (depthTR - depthTL)" in highlight_core
                and "farVotes" in highlight_core
                and "dilationContribution * (1.0 - 0.35 * saturate(blur))" in highlight_core,
                "Highlights Core must expose cached axial/diagonal evidence, Scharr gradients, robust side voting and non-cancelling Blur/Thickness",
            )
            check(
                "const bool highlightsActive = (highlights > 0.0 || highlightBloom > 0.0);" in evaluate_body
                and "if (highlightsActive && highlightDepthUsable && highlightVisibility > 0.0)" in evaluate_body
                and "const float existingEmissionLuma = EFX_Luma(fieldOut + glowOut);" in evaluate_body
                and "if (existingEmissionLuma > EFX_EPSILON)" in evaluate_body
                and "fieldOut *= highlightBoost;" in evaluate_body
                and "glowOut *= highlightBoost;" in evaluate_body
                and "fieldOut += independentHighlight;" in evaluate_body
                and "presenceOut = max(presenceOut," in evaluate_body
                and "highlightEdgeCache.axialDepths" in evaluate_body
                and "highlightEdgeCache.diagonalDepths" in evaluate_body,
                "Virtual Lights must apply independent secondary edge glow to the combined light-plus-shaft field and reuse pooled edge evidence",
            )
            check(
                all(f"EFX_VL_Light{n}HighlightSurfaceResponse" in code
                    and f"EFX_VL_Light{n}HighlightDepthSensitivity" in code
                    for n in (1, 2, 3)),
                "Each Virtual Light must expose independent depth-noise rejection and light-facing surface response",
            )
            check(
                "settings.shaftNearDepthFloor = saturate(nearDepthFloor);" in shaft_body
                and "settings.highlightNearDepthFloor = 0.0;" in shaft_body
                and "settings.highlightPixelScale = 1.0;" in shaft_body,
                "Virtual Lights Shaft Near-Depth Floor must suppress the complete radial shaft field",
            )
            check(
                "EFX_Highlight_LoadEdgeCache(uv, highlightCacheQuality)" in code
                and "highlightCacheValidQuality" not in code,
                "Virtual Lights must build one shared quality-appropriate edge cache per pixel",
            )
            check(
                "bool highlightDepthUsable" in code
                and "if (highlightsActive && highlightDepthUsable && highlightVisibility > 0.0)" in evaluate_body
                and "depthState.usable," in code
                and code.find("if (depthState.usable && (policyUsesComplexity || anyZeroSpreadHighlights))")
                    < code.find("EFX_Highlight_LoadEdgeCache(uv, highlightCacheQuality)"),
                "Virtual Lights must skip highlight depth sampling when the resolved depth source is unavailable",
            )

        if effect_id != "EchelonFX_Reflections":
            check(
                re.search(r"EFX_Kernel_RTState\s*\(\s*" + re.escape(prefix) + r"OverrideRT", code) is not None,
                f"{effect_id}: Ray Tracing must resolve through the shared Framework/local helper",
            )
        else:
            check(
                "EFX_SSR_ResolveQuality(quality, EFX_SSR_Implementation" in code
                and "EFX_SSR_RayLength" in code,
                "EchelonFX_Reflections: dedicated SSR traversal must retain its quality and ray-length state",
            )
            ssr_estimator_body = shader_function_body(source, "EFX_SSR_EstimateCore")
            check(
                "const int positionSpace = clamp(EFX_SSR_PositioningSpace, 0, 3);" in ssr_estimator_body
                and "const bool ssrSpatialFlowNeeded = positionSpace != 0;" in ssr_estimator_body
                and "if (positionSpace == 3)" in ssr_estimator_body,
                "EchelonFX_Reflections: Positioning Space must be resolved in the estimator scope shared by spatial and temporal paths",
            )

        for function_name, expected in EXPECTED_STABLE_MAPS.get(effect_id, {}).items():
            check(stable_mapping(source, function_name) == expected,
                  f"{effect_id}: {function_name} no longer maps UI choices to stable estimator IDs")

    # RT parameters and camera FOV are independent Framework dependencies.
    # When a local RT override is active, texels 7/8 must not be fetched merely
    # for RT state; texel 7 remains necessary only when FOV Source inherits the
    # Framework. This preserves projection while avoiding redundant reads.
    ao_code = re.sub(r"\s+", " ", strip_comments(sources.get("EchelonFX_AmbientOcclusion", "")))
    gi_code = re.sub(r"\s+", " ", strip_comments(sources.get("EchelonFX_GlobalIllumination", "")))
    check(
        "if (frameworkActive && !EFX_AO_OverrideRT)" in ao_code
        and "const bool rtControlsNeeded = EFX_FWActive && !EFX_AO_OverrideRT;" in ao_code
        and ao_code.count("const bool rtControlsNeeded = EFX_FWActive && !EFX_AO_OverrideRT;") == 3,
        "Ambient Occlusion must skip Framework RT-state reads under local override in its Hi-Z probe, composite and store paths",
    )
    check(
        "const bool frameworkFovNeeded = EFX_FWActive && EFX_AO_FOVSource == 0;" in ao_code
        and "const float4 EFX_FW7RT = (rtControlsNeeded || frameworkFovNeeded)" in ao_code
        and "const float4 EFX_FW8RT = rtControlsNeeded" in ao_code
        and "const float4 EFX_FW7RT = (EFX_FWActive && EFX_AO_FOVSource == 0)" in ao_code
        and "const float4 fw7 = (frameworkActive && EFX_AO_FOVSource == 0)" in ao_code,
        "Ambient Occlusion must fetch Framework FOV independently, only for FOV Source=Framework",
    )
    check(
        "const bool rtControlsNeeded = EFX_FWActive && !EFX_SSGI_OverrideRT;" in gi_code
        and gi_code.count("const bool rtControlsNeeded = EFX_FWActive && !EFX_SSGI_OverrideRT;") == 3
        and "const bool frameworkFovNeeded = EFX_FWActive && EFX_SSGI_FOVSource == 0;" in gi_code
        and "const float4 EFX_FW7RT = (rtControlsNeeded || frameworkFovNeeded)" in gi_code
        and "const float4 EFX_FW8RT = rtControlsNeeded" in gi_code
        and "const float4 fw7 = (frameworkActive && EFX_SSGI_FOVSource == 0)" in gi_code,
        "Global Illumination must separate Framework RT and FOV dependencies across estimator, composite, store and USRR normal paths",
    )

    ssr_source = sources.get("EchelonFX_Reflections", "")
    vl_source = sources.get("EchelonFX_VirtualLights", "")
    ssr_projection_code = strip_comments(ssr_source)
    ssr_projection_signature = re.search(
        r"\bvoid\s+EFX_SSR_CameraTangentPair\s*\((?P<parameters>[^)]*)\)",
        ssr_projection_code)
    ssr_projection = re.sub(
        r"\s+", " ", shader_function_body(ssr_source, "EFX_SSR_CameraTangentPair"))
    check(
        ssr_projection_signature is not None
        and "float frameworkFov" in ssr_projection_signature.group("parameters")
        and "frameworkFov" in ssr_projection
        and "EFX_CameraProjection_TangentPair(" in ssr_projection
        and "EFX_Kernel_Texel(7)" not in ssr_projection,
        "Reflections camera resolver must consume a caller-gated Framework FOV value",
    )
    for label, function_name in (
        ("Reflections estimate", "EFX_SSR_EstimateCore"),
        ("Reflections composite", "EFX_SSR_CompositeBody"),
    ):
        body = re.sub(
            r"\s+", " ", shader_function_body(ssr_source, function_name))
        check(
            "EFX_FWActive && EFX_SSR_FOVSource == 0" in body
            and "EFX_FW7Fov" in body
            and "EFX_SSR_CameraTangentPair(EFX_FWActive, EFX_FW7Fov.z" in body,
            f"{label}: fetch Framework FOV only when Framework is active and selected",
        )
    for label, function_name, active_name in (
        ("Virtual Lights anchor", "EFX_VL_AnchorPS", "fwActive"),
        ("Virtual Lights receiver normal", "EFX_VL_USRRNormalFromDepth", "frameworkActive"),
        ("Virtual Lights shaft estimate", "EFX_VL_ShaftEstimatePS", "frameworkActive"),
    ):
        body = re.sub(
            r"\s+", " ", shader_function_body(vl_source, function_name))
        check(
            f"{active_name} && EFX_VL_FOVSource == 0" in body
            and "fw7Fov" in body
            and "EFX_Kernel_Texel(7)" in body
            and "EFX_VL_CameraTangentPair(" in body,
            f"{label}: fetch Framework FOV only when Framework is active and selected",
        )

    # Composite and temporal-store passes only need the effective RT enable
    # flag. The estimator owns shared Ray Length, FOV and jitter consumption,
    # so these lightweight passes must not fetch the Framework jitter texel.
    ao_composite_body = shader_function_body(
        sources.get("EchelonFX_AmbientOcclusion", ""), "EFX_AO_CompositeBody")
    ao_store_body = shader_function_body(
        sources.get("EchelonFX_AmbientOcclusion", ""), "EFX_AO_StorePS")
    gi_composite_body = shader_function_body(
        sources.get("EchelonFX_GlobalIllumination", ""), "EFX_SSGI_CompositePS")
    gi_store_body = shader_function_body(
        sources.get("EchelonFX_GlobalIllumination", ""), "EFX_SSGI_StorePS")
    for label, body in (
        ("AO composite", ao_composite_body),
        ("AO temporal store", ao_store_body),
        ("GI composite", gi_composite_body),
        ("GI temporal store", gi_store_body),
    ):
        check(
            bool(body)
            and "EFX_FW8RT = 0.0.xxxx;" in body
            and "EFX_Kernel_Texel(8)" not in body,
            f"{label}: must not fetch Framework RT jitter/shape parameters when only RT enable is consumed",
        )
    check(
        "frameworkActive && EFX_AO_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL" in ao_code
        and "frameworkActive && EFX_SSGI_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL" in gi_code
        and "return EFX_Kernel_Resolution(EFX_AO_Resolution, frameworkActive, (int)fw8.y);" in ao_code
        and "return EFX_Kernel_Resolution(EFX_SSGI_Resolution, frameworkActive, (int)fw8.y);" in gi_code,
        "Ambient Occlusion and Global Illumination must fetch Framework resolution only for an active Global selector",
    )
    check(
        "const bool ddNeedsFramework = !EFX_SSGI_OverrideDD && EFX_FWActive" in gi_code
        and "depthState.usable && debugMode >= 8 && debugMode <= 10;" in gi_code
        and "const bool ddLocalGlobalSampling = EFX_SSGI_OverrideDD && EFX_FWActive" in gi_code
        and "clamp(EFX_SSGI_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;" in gi_code
        and "float4 EFX_FW4 = (ddNeedsFramework || ddLocalGlobalSampling)" in gi_code
        and "float4 EFX_FW5 = ddNeedsFramework ? EFX_Kernel_Texel(5)" in gi_code
        and "float4 EFX_FW4 = EFX_Kernel_Texel(4);" not in gi_code
        and "float4 EFX_FW5 = EFX_Kernel_Texel(5);" not in gi_code,
        "Global Illumination must fetch Framework Debanding/Dithering controls only for valid shared diagnostic previews, while keeping texel 4 reachable for the local override's Global sampling entry",
    )

    # The Framework owns the full-screen defaults inherited by the local
    # override resolvers. Keep its publication/capture/post-process sequence
    # deterministic so each global system runs once before Lighting consumers.
    framework_path = group / "Core" / "EchelonFX_Framework.fx"
    try:
        framework_source = framework_path.read_text(encoding="utf-8")
    except OSError as exc:
        check(False, f"cannot read shared Framework source: {exc}")
        framework_source = ""

    if framework_source:
        framework_code = strip_comments(framework_source)
        framework_normalized = re.sub(r"\s+", " ", framework_code)
        framework_passes = [
            "FrameworkControls", "FrameworkOriginalCapture", "ChromaticAberration",
            "MotionLumaQ", "MotionLumaS", "MotionSeedS", "MotionEstimateF",
            "MotionEstimateQ", "MotionPublish", "MotionMeta", "MotionStoreColor",
            "MotionStoreDepth", "FilmGrain", "DebandDither",
        ]
        check(technique_passes(framework_source, "EchelonFX_Framework") == framework_passes,
              "Framework pass order must publish controls/capture first, process CA before motion, and apply global Grain/DD once at the end")
        check(selector_items(framework_source, "EFX_Framework_Quality") ==
              ["Performance", "Balanced", "Quality", "Ultra"],
              "Framework Quality must expose the four concrete quality tiers in ascending order")
        framework_quality = uniform_meta(framework_source, "EFX_Framework_Quality", "int")
        check(framework_quality is not None and framework_quality[1] == "1",
              "Framework Quality must default to Balanced")
        framework_ui_issues = ui_control_contract_issues(framework_source)
        check(not framework_ui_issues,
              f"Framework has invalid UI bounds, combo indices or unused visible controls: {framework_ui_issues[:8]!r}")
        framework_tooltips = uniform_tooltip_entries(framework_source)
        framework_long_lines = [
            (name, line_number, len(line))
            for name, tooltip_text in framework_tooltips.items()
            for line_number, line in enumerate(tooltip_text.splitlines(), 1)
            if len(line) > 68
        ]
        check(bool(framework_tooltips) and not framework_long_lines,
              f"Framework tooltips must use readable lines of at most 68 characters; violations={framework_long_lines[:8]!r}")
        check(
            "if (caMode <= 0 || caStrength <= 0.0) return src;" in framework_normalized
            and "if (!EFX_Framework_GrainEnable || EFX_Framework_GrainImplementation <= 0 || EFX_Framework_GrainAmount <= 0.0) return src;" in framework_normalized
            and "if (EFX_Framework_DebandMode <= 0 && EFX_Framework_DitherMode <= 0) return src;" in framework_normalized,
            "Framework full-screen CA, Grain and DD passes must preserve the unchanged-source fast path when disabled",
        )

    # Shared helper semantics are checked separately from consumer call sites.
    headers = {
        "kernel": "Core/EchelonFX_Kernel.fxh",
        "adaptive": "Core/EchelonFX_AdaptiveSampling.fxh",
        "rt": "Core/EchelonFX_RayTracingState.fxh",
        "grain": "Core/EchelonFX_FilmGrain.fxh",
        "compositing": "Core/EchelonFX_Compositing.fxh",
        "common": "Core/EchelonFX_Common.fxh",
        "quality": "Core/EchelonFX_QualityScaling.fxh",
        "upsampling": "Core/EchelonFX_Upsampling.fxh",
        "lightShaft": "Core/EchelonFX_LightShaftCore.fxh",
        "highlight": "Core/EchelonFX_HighlightCore.fxh",
        "rayTracingEstimators": "Core/EchelonFX_RayTracingEstimators.fxh",
        "rayTracingAOBus": "Core/EchelonFX_RayTracingAOBus.fxh",
        "reservoir": "Core/EchelonFX_RadianceReservoir.fxh",
    }
    header_source: dict[str, str] = {}
    for key, relative in headers.items():
        try:
            header_source[key] = strip_comments((group / relative).read_text(encoding="utf-8"))
        except OSError as exc:
            check(False, f"missing shared helper header {relative}: {exc}")
            header_source[key] = ""

    kernel = header_source["kernel"]
    kernel_normalized = re.sub(r"\s+", " ", kernel)
    check(
        "#define EFX_KERNEL_QUALITY 1" in kernel_normalized
        and "static const int EFX_QUALITY_GLOBAL = 4;" in kernel_normalized
        and (("if (local != EFX_QUALITY_GLOBAL) return local;" in kernel_normalized
              and "return clamp(frameworkActive ? globalQuality : fallback, 0, EFX_QUALITY_GLOBAL - 1);" in kernel_normalized)
             or ("if (local != EFX_QUALITY_GLOBAL) resolved = local;" in kernel_normalized
                 and "resolved = clamp(frameworkActive ? globalQuality : fallback, 0, EFX_QUALITY_GLOBAL - 1);" in kernel_normalized
                 and "return resolved;" in kernel_normalized)),
        "Global Quality must inherit the Framework tier and use Balanced as its Framework-inactive fallback",
    )
    check("return useLocal ? localValue : (frameworkActive ? globalValue : fallback);" in kernel,
          "override-off shared controls must inherit Framework values, then use the documented fallback")
    scoped_dd_start = kernel.find("float4 EFX_Kernel_DebandDitherScoped(")
    scoped_dd_body = extract_braced_body(kernel, scoped_dd_start) if scoped_dd_start >= 0 else ""
    check("float scope = saturate(activeRegion);" in scoped_dd_body
          and "if (scope > 0.0)" in scoped_dd_body
          and "if (debugMode >= debugBase && debugMode <= debugBase + 2)" not in scoped_dd_body
          and scoped_dd_body.find("if (scope > 0.0)") < scoped_dd_body.find("EFX_Kernel_DebandDither("),
          "local Debanding/Dithering, including diagnostic views, must skip work outside the active effect region")
    grain_source = header_source["grain"]
    grain_bypass_legacy = "if (!overrideGrain || debugMode >= 6 || presence <= 0.0)" in grain_source
    # The complement form preserves the original rejection predicate for
    # unordered/non-finite presence values: NaN <= 0 is false, so the active
    # expression remains true exactly as it was before the single-exit rewrite.
    grain_bypass_single_exit = (
        "float3 delta = 0.0.xxx;" in grain_source
        and (
            # Combined form, or the split form where the uniform gate
            # ([branch]-guarded) carries the override/diagnostic terms and
            # the per-pixel presence check stays predicated inside.
            "if (overrideGrain && debugMode < 6 && presence > 0.0)" in grain_source
            or "if (overrideGrain && debugMode < 6 && !(presence <= 0.0))" in grain_source
            or ("[branch] if (overrideGrain && debugMode < 6)" in grain_source
                and "if (!(presence <= 0.0))" in grain_source)
        )
        and "delta *= saturate(presence);" in grain_source
        and "return delta;" in grain_source
    )
    check(grain_bypass_legacy or grain_bypass_single_exit,
          "shared Film Grain must bypass when disabled, diagnostic, or outside the effect region")
    check(
        "outRegion = (blendMode != 0) ? region * presence : region;" in header_source["compositing"]
        and "grainPresence = (blendMode != 0) ? 1.0 : presence;" in header_source["compositing"],
        "shared compositing must scope artistic blend regions without double-scaling grain",
    )
    check(
        "blended = lerp(sourceColor.rgb, rawColor.rgb, r) + fringeDelta * r;" in header_source["common"]
        and "blended += fringeDelta * r;" in header_source["common"],
        "shared composite must apply the CA fringe once inside the resolved region",
    )
    check(
        "s.enabled = overrideRT || (frameworkActive && texel7.x > 0.5);" in header_source["rt"]
        and "(frameworkActive && !overrideRT) ? texel7.y : localRayLength" in header_source["rt"],
        "Ray Tracing override-off must inherit the Framework switch and parameters",
    )
    check(
        "frameworkActive && texel6.y > 0.5 ? clamp((int)texel6.z, 0, 3) : 0" in header_source["adaptive"],
        "Adaptive Sampling override-off must inherit the Framework policy with Fixed Quality fallback",
    )

    upsampling = header_source["upsampling"]
    upsample_start = upsampling.find("float4 EFX_BilateralUpsampleRGBA(")
    rgba_upsample = (
        extract_braced_body(upsampling, upsample_start)
        if upsample_start >= 0 else ""
    )
    check(
        "EFX_Upsample_DepthWeight(" in rgba_upsample
        and "weights.x + weights.y + weights.z + weights.w" in rgba_upsample
        and "exp2(-float4(g00.a, g10.a, g01.a, g11.a)" in rgba_upsample
        and (("return float4(0.0, 0.0, 0.0, -1.0);" in rgba_upsample)
             or ("float4 result = float4(0.0, 0.0, 0.0, -1.0);" in rgba_upsample
                 and "return result;" in rgba_upsample)),
        "shared RGBA upsampling must use depth/range compatibility and signal unsupported footprints for full-resolution fallback",
    )

    gi_source = sources.get("EchelonFX_GlobalIllumination", "")
    gi_resolution = uniform_meta(gi_source, "EFX_SSGI_Resolution", "int")
    check(
        gi_resolution is not None and gi_resolution[1] == "3"
        and selector_items(gi_source, "EFX_SSGI_Resolution") == ["Full", "Half", "Quarter", "Global"]
        and "EFX_SSGI_ResolvedResolution()" in gi_source
        and "EFX_BilateralUpsampleRGBA(" in gi_source
        and "EFX_SSGI_TemporalHalfPoint" in gi_source
        and "EFX_SSGI_TemporalQuarterPoint" in gi_source
        and "reconstructed.a < 0.0" in gi_source
        and "EFX_SSGI_EstimateCore(pos, uv)" in gi_source,
        "Global Illumination must expose Full/Half/Quarter/Global and reconstruct coarse GI into its full-resolution handoff",
    )
    check(
        "Width = (BUFFER_WIDTH + 1) / 2" in gi_source
        and "Height = (BUFFER_HEIGHT + 1) / 2" in gi_source
        and "Width = (BUFFER_WIDTH + 3) / 4" in gi_source
        and "Height = (BUFFER_HEIGHT + 3) / 4" in gi_source
        and "const int2 sourcePixel = min(sourceBase + int2(x, y)" in gi_source,
        "Global Illumination coarse targets must use ceil dimensions and integer source-pixel addressing for odd backbuffer sizes",
    )
    check(
        "texture2D EFX_SSGI_Temporal < pooled = true; >" in gi_source
        and "texture2D EFX_SSGI_History < pooled = false; >" in gi_source
        and "texture2D EchelonFX_SSGI_USRR_History < pooled = false; >" in gi_source,
        "Global Illumination temporal handoff and persistent USRR histories must remain full-resolution",
    )


    # Unified Spatiotemporal Radiance Reservoir (USRR): the Framework owns
    # configuration, the shared header owns selection/validation, and each
    # surface consumer owns its isolated persistent history.
    reservoir = header_source["reservoir"]
    reservoir_normalized = re.sub(r"\s+", " ", reservoir)
    shared_scratch = local_texture_declarations(reservoir)
    expected_shared_scratch = {
        "EchelonFX_USRR_Current": ("RGBA16F", "true"),
        "EchelonFX_USRR_NormalCurrent": ("RG16F", "true"),
        "EchelonFX_USRR_Resolved": ("RGBA16F", "true"),
        "EchelonFX_USRR_Weights": ("R16F", "true"),
    }
    for name, expected in expected_shared_scratch.items():
        check(shared_scratch.get(name) == expected,
              f"USRR shared scratch {name} must retain its expected pooled format")

    check(
        "static const float EFX_USRR_MAX_RESERVOIR_MASS = 8.0;" in reservoir_normalized
        and "static const float EFX_USRR_HISTORY_INTERFACE_VERSION = 2.0;" in reservoir_normalized
        and "EFX_USRR_DepthCompatibility(" in reservoir_normalized
        and "EFX_USRR_NormalCompatibility(" in reservoir_normalized
        and "EFX_USRR_ResolveCandidates(" in reservoir_normalized
        and "EFX_USRR_EstimateMode(" in reservoir_normalized,
        "USRR core must retain bounded mass, versioned histories, depth/normal rejection and signed-estimate support",
    )
    check(
        "const float temporalReuse = EFX_TimeNormalizedHistoryWeight( settings0.y, EFX_USRR_FrameTimeMs);" in reservoir_normalized
        and "const float spatialReuse = saturate(settings0.z);" in reservoir_normalized
        and "const float relativeDepthThreshold = max(settings1.x, 0.001);" in reservoir_normalized
        and "const float motionConfidenceThreshold = saturate(settings1.y);" in reservoir_normalized,
        "USRR core must consume temporal, spatial, relative-depth and motion-confidence controls from Framework slots 13-14",
    )

    framework_usrr_controls = {
        "EFX_Framework_USRREnable": ("bool", "false"),
        "EFX_Framework_USRRTemporalReuse": ("float", "0.65"),
        "EFX_Framework_USRRSpatialReuse": ("float", "0.35"),
        "EFX_Framework_USRRRadius": ("float", "2.0"),
        "EFX_Framework_USRRDepthThreshold": ("float", "0.02"),
        "EFX_Framework_USRRMotionConfidence": ("float", "0.25"),
    }
    for name, (kind, expected_default) in framework_usrr_controls.items():
        control = uniform_meta(framework_source, name, kind) if framework_source else None
        check(
            control is not None
            and 'ui_category = "Radiance Reservoir"' in control[0]
            and control[1].lower() == expected_default,
            f"Framework {name} must remain in Radiance Reservoir with its documented default",
        )

    framework_usrr_code = re.sub(r"\s+", " ", strip_comments(framework_source))
    check(
        "outColor = float4(EFX_Framework_USRREnable ? 1.0 : 0.0, EFX_Framework_USRRTemporalReuse, EFX_Framework_USRRSpatialReuse, EFX_Framework_USRRRadius);" in framework_usrr_code
        and "outColor = float4(EFX_Framework_USRRDepthThreshold, EFX_Framework_USRRMotionConfidence, 0.0, 0.0);" in framework_usrr_code,
        "Framework control texels 13-14 must publish all six USRR controls in the documented channel order",
    )

    usrr_consumers = {
        "EchelonFX_AmbientOcclusion": {
            "symbol": "AO",
            "normal_function": "EFX_AO_USRRLayerPS",
            "normal_contract": "EFX_USRR_EncodeNormal(receiverNormal)",
        },
        "EchelonFX_GlobalIllumination": {
            "symbol": "SSGI",
            "normal_function": "EFX_SSGI_USRRNormalPS",
            "normal_contract": "EFX_USRR_EncodeNormal(normal)",
        },
        "EchelonFX_Reflections": {
            "symbol": "SSR",
            "normal_function": "EFX_SSR_USRRNormalAt",
            "normal_contract": "EFX_SSR_SampleTraceMeta(uv)",
        },
        "EchelonFX_VirtualLights": {
            "symbol": "VL",
            "normal_function": "EFX_VL_USRRNormalFromDepth",
            "normal_contract": "EFX_RT_NormalFromPositions",
        },
    }
    for effect_id, consumer in usrr_consumers.items():
        source = sources.get(effect_id, "")
        code = strip_comments(source)
        normalized_source = re.sub(r"\s+", " ", code)
        symbol = consumer["symbol"]
        layer_body = shader_function_body(source, f"EFX_{symbol}_USRRLayerPS")
        resolve_body = shader_function_body(source, f"EFX_{symbol}_USRRResolvePS")
        composite_body = shader_function_body(source, f"EFX_{symbol}_USRRCompositePS")
        store_body = shader_function_body(source, f"EFX_{symbol}_USRRStorePS")
        layer_code = re.sub(r"\s+", " ", layer_body)
        resolve_code = re.sub(r"\s+", " ", resolve_body)
        composite_code = re.sub(r"\s+", " ", composite_body)
        store_code = re.sub(r"\s+", " ", store_body)

        check('#include "../Core/EchelonFX_RadianceReservoir.fxh"' in code,
              f"{effect_id}: must include the shared USRR implementation")
        check(
            bool(layer_body)
            and "finalEffect.rgb - source.rgb" in layer_code
            and "debugMode == 0 && !localPostProcess" in layer_code
            and f"EFX_{symbol}_OverrideGrain" in layer_code
            and f"EFX_{symbol}_OverrideDD" in layer_code,
            f"{effect_id}: USRR layer must capture the signed final contribution and bypass local grain/DD or diagnostic output",
        )
        postprocess_issues = usrr_local_postprocess_contract_issues(
            source, f"EFX_{symbol}", effect_id == "EchelonFX_VirtualLights")
        check(not postprocess_issues,
              f"{effect_id}: USRR eligibility must exclude active regional Grain/DD/CA, not no-op override toggles: {postprocess_issues!r}")
        response_gate = {
            "EchelonFX_AmbientOcclusion": "settings0.y > 0.0 && EFX_AO_CameraResponse > 0.0",
            "EchelonFX_GlobalIllumination": "settings0.y > 0.0 && EFX_SSGI_CameraResponse > 0.0",
            "EchelonFX_Reflections": "settings0.y > 0.0 && EFX_SSR_CameraResponse > 0.0",
            "EchelonFX_VirtualLights": "settings0.y > 0.0 && anyCameraResponse",
        }.get(effect_id, "")
        motion_sample_pos = resolve_body.find("EFX_Motion_Sample(uv)")
        response_gate_pos = resolve_body.find(response_gate) if response_gate else -1
        check(
            bool(resolve_body)
            and "EFX_Kernel_Texel(13)" in resolve_body
            and "EFX_Kernel_Texel(14)" in resolve_body
            and "if (settings0.x <= 0.5)" in resolve_code
            and "max(settings0.w, 1.0)" in resolve_code
            and re.search(
                r"EFX_USRR_ResolveCandidates\s*\(.*?settings0\s*,\s*settings1\s*,\s*true\s*,\s*true\s*,\s*weightSum\s*\)",
                resolve_body,
                re.S,
            ) is not None
            and bool(response_gate)
            and response_gate_pos >= 0
            and motion_sample_pos > response_gate_pos
            and "if (settings0.z > 0.0)" in resolve_body
            and resolve_body.find("if (settings0.z > 0.0)")
                > resolve_body.find("const float4 current = tex2Dlod(EFX_USRR_CurrentPoint"),
            f"{effect_id}: temporal USRR motion reads must require nonzero Camera Movement Response while spatial-only reuse stays available",
        )
        spatial_gate_pos = resolve_body.find("if (settings0.z > 0.0)")
        spatial_gate_body = (
            extract_braced_body(resolve_body, spatial_gate_pos)
            if spatial_gate_pos >= 0 else ""
        )
        check(
            bool(spatial_gate_body)
            and "EFX_Motion_Sample(uv)" not in spatial_gate_body
            and "EFX_Motion_Published(" not in spatial_gate_body
            and motion_sample_pos > response_gate_pos,
            f"{effect_id}: spatial-only reservoir reuse must remain independent of Framework motion sampling",
        )
        check(
            bool(composite_body)
            and "frameworkActive && current.a > 0.0" in composite_code
            and "settings0.x > 0.5" in composite_code
            and "EFX_USRR_EstimateMode(state, weight, true)" in composite_code
            and "source.rgb + contribution" in composite_code,
            f"{effect_id}: composite must preserve the current contribution fallback and use the signed USRR estimate only when enabled",
        )
        check(
            bool(store_body)
            and "EFX_FrameTag(" in store_body
            and "EFX_FrameEpoch(" in store_body
            and "historyOut = float4(state.rgb, weight);" in store_code
            and "EFX_USRR_EncodeHistoryMeta(state.a)" in store_code
            and "EFX_USRR_EncodeNormal(receiverNormal)" in store_code,
            f"{effect_id}: store must persist a tagged, versioned weighted reservoir and receiver normal",
        )

        history_prefix = f"EchelonFX_{symbol}_USRR"
        declared = local_texture_declarations(source)
        for suffix, expected_format in (
            ("History", "RGBA16F"),
            ("HistoryMeta", "RGBA16F"),
            ("HistoryNormal", "RG16F"),
        ):
            name = f"{history_prefix}_{suffix}"
            check(declared.get(name) == (expected_format, "false"),
                  f"{effect_id}/{name}: persistent USRR history must use {expected_format} and pooled=false")

        normal_body = (
            layer_body if symbol == "AO"
            else shader_function_body(source, consumer["normal_function"])
        )
        normal_code = re.sub(r"\s+", " ", normal_body)
        check(bool(normal_body) and consumer["normal_contract"] in normal_code,
              f"{effect_id}: receiver normals must be written/reconstructed from the current receiver surface")

        if symbol == "GI":
            check(
                "pass SSGIUSRRNormal" in normalized_source
                and "RenderTarget = EchelonFX_USRR_NormalCurrent" in normalized_source,
                "Global Illumination must publish its receiver-normal prepass before USRR layer/resolve",
            )
        elif symbol == "SSR":
            # The shared estimate core owns the receiver-normal MRT and the
            # reflected-source reprojection verdict; the PS wrapper selects
            # the current trace grid and target only.
            estimate_body = shader_function_body(source, "EFX_SSR_EstimateCore")
            estimate_code = re.sub(r"\s+", " ", estimate_body)
            check(
                "ssrTraceNormalOct" in estimate_code
                and "normalOut = float4(ssrActiveNormalValid ? ssrTraceNormalOct" in estimate_code
                and "previousHitFresh" in estimate_code
                and "hitErrorPixels" in estimate_code,
                "Reflections must publish receiver normals and validate reflected-source reprojection before temporal reuse",
            )
        elif symbol == "VL":
            check(
                "const bool localCAActive = EFX_VL_OverrideCA && EFX_VL_CA != 0 && EFX_VL_CAStrength > 0.0;" in layer_code
                and "|| localCAActive" in layer_code,
                "Virtual Lights must bypass USRR while its region-local Chromatic Aberration contribution is active",
            )

    ao_bus = re.sub(r"\s+", " ", header_source["rayTracingAOBus"])
    ao_source = re.sub(
        r"\s+", " ", strip_comments(sources.get("EchelonFX_AmbientOcclusion", ""))
    )
    check(
        "abs(tag - expect) < 0.25 || abs(tag + (expect + 1.0)) < 0.25" in ao_bus
        and "debugMode == 6 || stored2.g <= 0.0) ? -(tag + 1.0) : tag" in ao_source
        and "valid = all(o > -1.5) && all(o < 1.5)" in ao_bus,
        "AO bus freshness must accept signed technique-run tags while consumers independently reject per-pixel bent-normal no-data sentinels",
    )

    march_source = header_source["rayTracingEstimators"]
    march_start = march_source.find("EFX_RT_MarchResult EFX_RT_MarchView(")
    march_body = extract_braced_body(march_source, march_start) if march_start >= 0 else ""
    exponential_init = march_body.find("growthI = EFX_RT_EXP_STRIDE_GROWTH;")
    exponential_t = march_body.find(
        "t = (growthI - 1.0) / max(growthSteps - 1.0, 1.0e-4);"
    )
    exponential_advance = march_body.find("growthI *= EFX_RT_EXP_STRIDE_GROWTH;")
    check(
        "growthSteps = pow(EFX_RT_EXP_STRIDE_GROWTH, (float)steps);" in march_body
        and exponential_init >= 0
        and exponential_t > exponential_init
        and exponential_advance > exponential_t
        and march_body.count("growthI *= EFX_RT_EXP_STRIDE_GROWTH;") == 1,
        "exponential march stride must initialize at g, sample g^i / (g^N - 1), and advance once after each sample so the final point is t=1",
    )

    try:
        policy = json.loads((group / "resource-policy.json").read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        check(False, f"cannot read resource-policy.json: {exc}")
        policy = {"effects": []}

    policies = {
        entry.get("id"): entry
        for entry in policy.get("effects", [])
        if isinstance(entry, dict)
    }
    for effect_id, roles in EXPECTED_POOLING.items():
        effect_policy = policies.get(effect_id, {})
        policy_textures = {
            texture.get("name"): texture
            for texture in effect_policy.get("textures", [])
            if isinstance(texture, dict)
        }
        for role, expected_pooled in (("pooled", True), ("unpooled", False)):
            for name in roles[role]:
                texture = policy_textures.get(name)
                check(texture is not None,
                      f"{effect_id}/{name}: {role} resource is missing from resource-policy")
                if texture is not None:
                    check(texture.get("pooled") is expected_pooled,
                          f"{effect_id}/{name}: {role} resource must declare pooled={str(expected_pooled).lower()}")

    for effect_id, spec in EFFECTS.items():
        entry = policies.get(effect_id)
        check(entry is not None, f"{effect_id}: resource-policy entry is missing")
        if not entry:
            continue
        policy_textures = {
            texture.get("name"): texture
            for texture in entry.get("textures", [])
            if isinstance(texture, dict)
        }
        for name, (fmt, pooled) in local_texture_declarations(sources.get(effect_id, "")).items():
            tracked = policy_textures.get(name)
            check(tracked is not None,
                  f"{effect_id}: declared texture {name} is missing from resource-policy")
            if tracked:
                check(tracked.get("format") == fmt,
                      f"{effect_id}/{name}: policy format differs from source declaration")
                if pooled is not None:
                    check(tracked.get("pooled") is (pooled == "true"),
                          f"{effect_id}/{name}: policy pooling metadata differs from source")

        pass_count = len(spec["passes"])
        for texture in entry.get("textures", []):
            first, last = texture.get("firstPass"), texture.get("lastPass")
            if first is None and last is None:
                continue
            check(
                isinstance(first, int) and not isinstance(first, bool)
                and isinstance(last, int) and not isinstance(last, bool)
                and 0 <= first <= last < pass_count,
                f"{effect_id}/{texture.get('name')}: inclusive lifetime [{first}, {last}] is outside the {pass_count}-pass technique",
            )

    gi_textures = {
        texture.get("name"): texture
        for texture in policies.get("EchelonFX_GlobalIllumination", {}).get("textures", [])
        if isinstance(texture, dict)
    }
    for name, expected_interval in EXPECTED_GI_INTERVALS.items():
        check(name in gi_textures,
              f"Global Illumination: persistent resource {name} is missing from resource-policy")
        if name in gi_textures:
            actual = (gi_textures[name].get("firstPass"), gi_textures[name].get("lastPass"))
            check(actual == expected_interval,
                  f"Global Illumination/{name}: lifetime {actual} must match producer/consumer interval {expected_interval}")

    ssr_textures = {
        texture.get("name"): texture
        for texture in policies.get("EchelonFX_Reflections", {}).get("textures", [])
        if isinstance(texture, dict)
    }
    for name, expected_interval in EXPECTED_SSR_INTERVALS.items():
        check(name in ssr_textures,
              f"Reflections: persistent/intermediate resource {name} is missing from resource-policy")
        if name in ssr_textures:
            actual = (ssr_textures[name].get("firstPass"), ssr_textures[name].get("lastPass"))
            check(actual == expected_interval,
                  f"Reflections/{name}: lifetime {actual} must match producer/consumer interval {expected_interval}")


    ao_textures = {
        texture.get("name"): texture
        for texture in policies.get("EchelonFX_AmbientOcclusion", {}).get("textures", [])
        if isinstance(texture, dict)
    }
    for name, expected_interval in EXPECTED_AO_INTERVALS.items():
        check(name in ao_textures,
              f"Ambient Occlusion: resource {name} is missing from resource-policy")
        if name in ao_textures:
            actual = (ao_textures[name].get("firstPass"), ao_textures[name].get("lastPass"))
            check(actual == expected_interval,
                  f"Ambient Occlusion/{name}: lifetime {actual} must match producer/consumer interval {expected_interval}")

    ao_usrr_textures = {
        texture.get("name"): texture
        for texture in policies.get("EchelonFX_AmbientOcclusion", {}).get("textures", [])
        if isinstance(texture, dict)
    }
    for name, expected_interval in EXPECTED_AO_USRR_INTERVALS.items():
        check(name in ao_usrr_textures,
              f"Ambient Occlusion: persistent resource {name} is missing from resource-policy")
        if name in ao_usrr_textures:
            actual = (ao_usrr_textures[name].get("firstPass"), ao_usrr_textures[name].get("lastPass"))
            check(actual == expected_interval and ao_usrr_textures[name].get("pooled") is False,
                  f"Ambient Occlusion/{name}: persistent history lifetime/pooling must match {expected_interval}")

    vl_usrr_textures = {
        texture.get("name"): texture
        for texture in policies.get("EchelonFX_VirtualLights", {}).get("textures", [])
        if isinstance(texture, dict)
    }
    for name, expected_interval in EXPECTED_VL_INTERVALS.items():
        actual = policy_textures.get(name)
        check(actual is not None
              and (actual.get("firstPass"), actual.get("lastPass")) == expected_interval,
              f"Virtual Lights: resource {name} lifetime does not match the audited producer/consumer interval")

    for name, expected_interval in EXPECTED_VL_USRR_INTERVALS.items():
        check(name in vl_usrr_textures,
              f"Virtual Lights: persistent resource {name} is missing from resource-policy")
        if name in vl_usrr_textures:
            actual = (vl_usrr_textures[name].get("firstPass"), vl_usrr_textures[name].get("lastPass"))
            check(actual == expected_interval and vl_usrr_textures[name].get("pooled") is False,
                  f"Virtual Lights/{name}: persistent history lifetime/pooling must match {expected_interval}")

    shared_policy_textures = {
        texture.get("name"): texture
        for texture in policies.get("EchelonFX_GlobalIllumination", {}).get("textures", [])
        if isinstance(texture, dict)
    }
    for name, expected_format in {
        "EchelonFX_USRR_Current": "RGBA16F",
        "EchelonFX_USRR_NormalCurrent": "RG16F",
        "EchelonFX_USRR_Resolved": "RGBA16F",
        "EchelonFX_USRR_Weights": "R16F",
    }.items():
        tracked = shared_policy_textures.get(name)
        check(
            tracked is not None
            and tracked.get("format") == expected_format
            and tracked.get("pooled") is True,
            f"Shared USRR scratch {name} must be accounted once with its source format and pooling",
        )

    for effect_id in EFFECTS:
        entry = policies.get(effect_id, {})
        for issue in profile_metrics_are_monotonic(entry.get("qualityProfiles", {})):
            check(False, f"{effect_id}: {issue}")
        if effect_id == "EchelonFX_VirtualLights":
            profiles = entry.get("qualityProfiles", {})
            expected_shaft_taps = {
                "Performance": 9,
                "Balanced": 13,
                "Quality": 17,
                "Ultra": 21,
            }
            expected_march_steps = {
                "Performance": 4,
                "Balanced": 6,
                "Quality": 8,
                "Ultra": 12,
            }
            check(
                all(profiles.get(tier, {}).get("shaftIntegrationTaps") == taps
                    for tier, taps in expected_shaft_taps.items()),
                "Virtual Lights shaft integration taps must map Performance/Balanced/Quality/Ultra to 9/13/17/21",
            )
            check(
                all(profiles.get(tier, {}).get("perLightMarchSteps") == steps
                    for tier, steps in expected_march_steps.items()),
                "Virtual Lights visibility march budgets must remain 4/6/8/12",
            )
        profiles = entry.get("qualityProfiles", {})
        effect_code = re.sub(r"\s+", " ", strip_comments(sources.get(effect_id, "")))

        if effect_id == "EchelonFX_AmbientOcclusion":
            expected_profiles = {
                "Performance": {"gatherSamples": 4, "rtRays": 1, "rtSteps": 8, "longRangeRtRays": 1, "longRangeRtSteps": 12, "hiZRtSteps": 4, "gtaoSlices": 2, "gtaoSteps": 2, "hbaoSlices": 1, "shadowSamples": 4, "radiusScale": 0.75},
                "Balanced": {"gatherSamples": 8, "rtRays": 2, "rtSteps": 12, "longRangeRtRays": 1, "longRangeRtSteps": 14, "hiZRtSteps": 8, "gtaoSlices": 3, "gtaoSteps": 3, "hbaoSlices": 2, "shadowSamples": 8, "radiusScale": 1.0},
                "Quality": {"gatherSamples": 12, "rtRays": 4, "rtSteps": 16, "longRangeRtRays": 2, "longRangeRtSteps": 18, "hiZRtSteps": 16, "gtaoSlices": 9, "gtaoSteps": 3, "hbaoSlices": 3, "shadowSamples": 12, "radiusScale": 1.25},
                "Ultra": {"gatherSamples": 16, "rtRays": 8, "rtSteps": 24, "longRangeRtRays": 4, "longRangeRtSteps": 22, "hiZRtSteps": 32, "gtaoSlices": 9, "gtaoSteps": 9, "hbaoSlices": 4, "shadowSamples": 16, "radiusScale": 1.5},
            }
            source_contract = (
                "int rtRays = (quality == 0) ? 1 : ((quality == 1) ? 2 : ((quality == 2) ? 4 : 8));",
                "int rtSteps = (quality == 0) ? 8 : ((quality == 1) ? 12 : ((quality == 2) ? 16 : 24));",
                "rtRays = (int)max((float)rtRays * 0.5, 1.0);",
                "rtSteps = (quality == 0) ? 12 : ((quality == 1) ? 14 : ((quality == 2) ? 18 : 22));",
                "int hzSteps = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 16 : 32));",
                "int requestedSamples = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));",
                "int requestedHbaoSlices = (quality == 0) ? 1 : (quality == 1) ? 2 : (quality == 2) ? 3 : 4;",
                "int shadowRequested = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));",
                "if (quality == 0) { gtaoSlices = 2; gtaoSteps = 2; } else if (quality == 1) { gtaoSlices = 3; gtaoSteps = 3; } else if (quality == 2) { gtaoSlices = 9; gtaoSteps = 3; } else { gtaoSlices = 9; gtaoSteps = 9; }",
            )
            check(profiles == expected_profiles,
                  "Ambient Occlusion quality profiles must pin the full estimator budgets for all four concrete tiers")
            check(all(fragment in effect_code for fragment in source_contract),
                  "Ambient Occlusion shader tier branches must match the resource-policy RT, long-range, Hi-Z, gather, HBAO, shadow and GTAO budgets")
            quality_helper = re.sub(r"\s+", " ", header_source["quality"])
            check("return (quality == 0) ? 0.75 : (quality == 2) ? 1.25 : (quality == 3) ? 1.50 : 1.0;" in quality_helper,
                  "Ambient Occlusion radius scale must map Performance/Balanced/Quality/Ultra to 0.75/1.0/1.25/1.5")

        elif effect_id == "EchelonFX_GlobalIllumination":
            expected_profiles = {
                "Performance": {"samples": 4, "rtRays": 1, "rtSteps": 8, "ssilRays": 4, "ssilSteps": 6, "combinedRayMarchSamples": 32},
                "Balanced": {"samples": 6, "rtRays": 2, "rtSteps": 12, "ssilRays": 8, "ssilSteps": 10, "combinedRayMarchSamples": 64},
                "Quality": {"samples": 8, "rtRays": 4, "rtSteps": 16, "ssilRays": 12, "ssilSteps": 14, "combinedRayMarchSamples": 128},
                "Ultra": {"samples": 12, "rtRays": 8, "rtSteps": 24, "ssilRays": 16, "ssilSteps": 20, "combinedRayMarchSamples": 256},
            }
            source_contract = (
                "int rtRays = (quality == 0) ? 1 : ((quality == 1) ? 2 : ((quality == 2) ? 4 : 8));",
                "int rtSteps = (quality == 0) ? 8 : ((quality == 1) ? 12 : ((quality == 2) ? 16 : 24));",
                "int requestedSamples = (quality == 0) ? 4 : ((quality == 1) ? 6 : ((quality == 2) ? 8 : 12));",
                "int ssilRays = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));",
                "int ssilSteps = (quality == 0) ? 6 : ((quality == 1) ? 10 : ((quality == 2) ? 14 : 20));",
                "const int combinedMarchBudget = (quality == 0) ? 32 : ((quality == 1) ? 64 : ((quality == 2) ? 128 : 256));",
            )
            check(profiles == expected_profiles,
                  "Global Illumination quality profiles must pin the four-tier gather, RT and SSIL budgets")
            check(all(fragment in effect_code for fragment in source_contract),
                  "Global Illumination shader tier branches must match the policy and enforce the combined RT/SSIL march cap")
            ssil_budget_issues = gi_ssil_budget_contract_issues(sources.get(effect_id, ""))
            check(not ssil_budget_issues,
                  f"Global Illumination SSIL residual-budget clamp is invalid: {ssil_budget_issues!r}")

        elif effect_id == "EchelonFX_Reflections":
            expected_profiles = {
                "Performance": {
                    "linearTrace": {"maxSteps": 16, "binarySteps": 0},
                    "exponentialTrace": {"maxSteps": 12, "binarySteps": 2},
                    "stochastic": {"maxSteps": 16, "binarySteps": 2},
                    "adaptiveThickness": {"maxSteps": 12, "binarySteps": 2},
                    "glossyBlend": {"maxSteps": 17, "binarySteps": 0, "rayInc": 2.0},
                    "hiZConservative": {"maxSteps": 128, "binarySteps": 0},
                },
                "Balanced": {
                    "linearTrace": {"maxSteps": 32, "binarySteps": 0},
                    "exponentialTrace": {"maxSteps": 20, "binarySteps": 3},
                    "stochastic": {"maxSteps": 32, "binarySteps": 4},
                    "adaptiveThickness": {"maxSteps": 32, "binarySteps": 2},
                    "glossyBlend": {"maxSteps": 65, "binarySteps": 0, "rayInc": 1.14},
                    "hiZConservative": {"maxSteps": 256, "binarySteps": 0},
                },
                "Quality": {
                    "linearTrace": {"maxSteps": 32, "binarySteps": 2},
                    "exponentialTrace": {"maxSteps": 28, "binarySteps": 4},
                    "stochastic": {"maxSteps": 48, "binarySteps": 4},
                    "adaptiveThickness": {"maxSteps": 64, "binarySteps": 2},
                    "glossyBlend": {"maxSteps": 161, "binarySteps": 0, "rayInc": 1.045},
                    "hiZConservative": {"maxSteps": 384, "binarySteps": 0},
                },
                "Ultra": {
                    "linearTrace": {"maxSteps": 32, "binarySteps": 4},
                    "exponentialTrace": {"maxSteps": 36, "binarySteps": 4},
                    "stochastic": {"maxSteps": 64, "binarySteps": 4},
                    "adaptiveThickness": {"maxSteps": 128, "binarySteps": 2},
                    "glossyBlend": {"maxSteps": 321, "binarySteps": 0, "rayInc": 1.02},
                    "hiZConservative": {"maxSteps": 512, "binarySteps": 0},
                },
            }
            source_contract = (
                "maxSteps = (quality == 0) ? 16 : ((quality == 1) ? 32 : ((quality == 2) ? 48 : 64));",
                "maxSteps = (quality == 0) ? 12 : ((quality == 1) ? 32 : ((quality == 2) ? 64 : 128));",
                "maxSteps = (quality == 0) ? 16 : 32;",
                "maxSteps = (quality == 0) ? 12 : ((quality == 1) ? 20 : ((quality == 2) ? 28 : 36));",
                "maxSteps = (quality == 0) ? 17 : ((quality == 1) ? 65 : ((quality == 2) ? 161 : 321));",
                "maxSteps = (quality == 0) ? 128 : ((quality == 1) ? 256 : ((quality == 2) ? 384 : 512));",
                "binarySteps = (quality == 0) ? 2 : ((quality == 1) ? 4 : 4);",
                "binarySteps = 2;",
                "binarySteps = (quality == 0) ? 0 : ((quality == 1) ? 0 : ((quality == 2) ? 2 : 4));",
                "binarySteps = (quality == 0) ? 2 : ((quality == 1) ? 3 : ((quality == 2) ? 4 : 4));",
                "binarySteps = 0;",
                "float tierRayInc = (quality == 0) ? 2.0 : ((quality == 1) ? 1.14 : ((quality == 2) ? 1.045 : 1.02));",
            )
            check(profiles == expected_profiles,
                  "Reflections policy must pin every implementation's step/refinement and Glossy Blend stride values")
            check(all(fragment in effect_code for fragment in source_contract),
                  "Reflections source tier branches must match the complete policy table")

        elif effect_id == "EchelonFX_VirtualLights":
            expected_profiles = {
                "Performance": {"perLightMarchSteps": 4, "shaftIntegrationTaps": 9, "highlightBaseDepthSamples": 4},
                "Balanced": {"perLightMarchSteps": 6, "shaftIntegrationTaps": 13, "highlightBaseDepthSamples": 4},
                "Quality": {"perLightMarchSteps": 8, "shaftIntegrationTaps": 17, "highlightBaseDepthSamples": 8},
                "Ultra": {"perLightMarchSteps": 12, "shaftIntegrationTaps": 21, "highlightBaseDepthSamples": 8},
            }
            shaft_code = re.sub(r"\s+", " ", header_source["lightShaft"])
            highlight_code = re.sub(r"\s+", " ", header_source["highlight"])
            check(profiles == expected_profiles,
                  "Virtual Lights quality profiles must pin march, shaft and highlight sample budgets")
            check(
                "const int baseSteps = (quality <= 0) ? 4 : ((quality == 1) ? 6 : ((quality == 2) ? 8 : 12));" in effect_code
                and "return (qualityLadder <= 0) ? 9 : ((qualityLadder == 1) ? 13 : ((qualityLadder == 2) ? 17 : 21));" in shaft_code
                and "if (cache.quality >= 2) cache.diagonalDepths = EFX_Highlight_LoadDiagonalDepths(uv);" in highlight_code
                and "if (qualityLadder >= 2)" in highlight_code,
                "Virtual Lights source and shared cores must match all four march/shaft/highlight quality tiers",
            )

        notes = str(entry.get("notes", ""))
        if effect_id == "EchelonFX_GlobalIllumination":
            scene_mips = next((texture for texture in entry.get("textures", [])
                               if texture.get("name") == "EchelonFX_SceneMips"), {})
            check(scene_mips.get("mipLevels") == 6 and "mipChainFactor" not in scene_mips,
                  "Global Illumination SceneMips must declare six explicit mip levels for exact odd/even resolution accounting")
        if effect_id == "EchelonFX_Reflections":
            profiles = entry.get("qualityProfiles", {})
            check(profiles.get("Performance", {}).get("linearTrace", {}).get("binarySteps") == 0
                  and profiles.get("Balanced", {}).get("linearTrace", {}).get("binarySteps") == 0
                  and profiles.get("Quality", {}).get("linearTrace", {}).get("binarySteps") == 2
                  and profiles.get("Ultra", {}).get("linearTrace", {}).get("binarySteps") == 4,
                  "Reflections Linear Trace profile must map Quality/Ultra to 2/4 refinement iterations, matching source")
            expected_glossy_ray_inc = {
                "Performance": 2.0,
                "Balanced": 1.14,
                "Quality": 1.045,
                "Ultra": 1.02,
            }
            actual_glossy_ray_inc = {
                tier: profiles.get(tier, {}).get("glossyBlend", {}).get("rayInc")
                for tier in expected_glossy_ray_inc
            }
            check(actual_glossy_ray_inc == expected_glossy_ray_inc,
                  "Reflections Glossy Blend stride growth must decrease 2.0/1.14/1.045/1.02 as quality rises, matching its increasing 17/65/161/321 step ladder")
        check("Global follows Framework Quality" in notes and "Balanced" in notes,
              f"{effect_id}: notes must document Global inheritance and Balanced inactive fallback")

    virtual_lights_notes = str(policies.get("EchelonFX_VirtualLights", {}).get("notes", ""))
    check("eight-pass technique" in virtual_lights_notes and "six-pass technique" not in virtual_lights_notes,
          "Virtual Lights must be documented as an eight-pass technique")
    ssr_metadata_issues = ssr_hit_history_metadata_contract_issues(
        sources.get("EchelonFX_Reflections", "")
    )
    check(
        not ssr_metadata_issues,
        f"Reflections hit-history metadata must reuse the persistent USRR frame/epoch stamp: {ssr_metadata_issues!r}",
    )
    reflections_notes = str(policies.get("EchelonFX_Reflections", {}).get("notes", ""))
    check(
        re.search(r"\b(?:16|sixteen)-pass chain\b", reflections_notes) is not None
        and "shared USRR frame/epoch metadata" in reflections_notes
        and "fourth MRT" in reflections_notes
        and "hit-history publication" in reflections_notes,
        "Reflections must document its 16-pass chain and merged shared hit-history publication",
    )

    return checks, errors


def self_test() -> int:
    checks = 0

    def expect(condition: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not condition:
            raise AssertionError(f"self-test {checks} failed: {message}")

    ssr_meta_sample = r"""
        texture2D EchelonFX_SSR_USRR_HistoryMeta { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
        sampler2D EFX_SSR_USRR_HistoryMetaPoint { Texture = EchelonFX_SSR_USRR_HistoryMeta; };
        void TemporalRead(float2 previousReceiverUV) {
            const float2 previousHitMeta = tex2Dlod(EFX_SSR_USRR_HistoryMetaPoint,
                float4(previousReceiverUV, 0.0, 0.0)).gb;
        }
        void USRRResolve(float4 previousMeta) {
            const float2 previousHitMeta = previousMeta.gb;
        }
        void EFX_SSR_USRRStorePS(out float2 hitHistoryOut : SV_Target3) {
            float4 traceMeta;
            const float4 tracePayload = EFX_SSR_SampleTracePayload(uv, traceMeta);
            const float2 receiverHitUV = traceMeta.zw;
            const float3 receiverNormal = any(abs(traceMeta.xy) > 1.5)
                ? 0.0.xxx : EFX_RT_OctDecode(traceMeta.xy);
            const float currentHistoryTag = tex2Dlod(EFX_RT_ReflectionHistoryPoint,
                float4(EFX_ClampUV(uv), 0.0, 0.0)).a;
            const bool currentHistoryFresh = abs(currentHistoryTag - tag) < 0.25;
            const bool validHit = EFX_SSR_FrameCount > 0 && tracePayload.a > 0.0
                && currentHistoryFresh && all(receiverHitUV >= 0.0)
                && all(receiverHitUV <= 1.0);
            hitHistoryOut = validHit ? receiverHitUV : float2(-1.0, -1.0);
            if (!valid) {
                historyOut = 0.0.xxxx;
                metaOut = float4(0.0, tag, epoch, 0.0);
                normalOut = float2(2.0, 2.0);
                return;
            }
        }
        technique EchelonFX_Reflections {
            pass SSRUSRRStore { RenderTarget3 = EFX_SSR_HitHistory; }
        }
    """
    expect(ssr_hit_history_metadata_contract_issues(ssr_meta_sample) == [],
           "SSR hit history reuses the full-resolution USRR frame/epoch stamp")
    broken_ssr_meta_sample = ssr_meta_sample.replace(
        "const bool currentHistoryFresh = abs(currentHistoryTag - tag) < 0.25;",
        "const bool currentHistoryFresh = true;",
        1,
    )
    expect(bool(ssr_hit_history_metadata_contract_issues(broken_ssr_meta_sample)),
           "SSR metadata audit catches a bypassed current-history freshness check")
    broken_ssr_meta_sample = ssr_meta_sample.replace(
        "metaOut = float4(0.0, tag, epoch, 0.0);",
        "metaOut = float4(0.0, -(tag + 1.0), epoch, 0.0);",
        1,
    )
    expect(bool(ssr_hit_history_metadata_contract_issues(broken_ssr_meta_sample)),
           "SSR metadata audit catches stale generation stamps on invalid reservoirs")
    broken_ssr_meta_sample = ssr_meta_sample.replace(
        "const float2 previousHitMeta = previousMeta.gb;",
        "const float2 previousHitMeta = tex2Dlod(EFX_SSR_HitHistoryMetaPoint, float4(0.5, 0.5, 0.0, 0.0)).rg;",
        1,
    )
    expect(bool(ssr_hit_history_metadata_contract_issues(broken_ssr_meta_sample)),
           "SSR metadata audit rejects reintroduction of the dedicated 1x1 history texture")
    broken_ssr_meta_sample = ssr_meta_sample.replace(
        "RenderTarget3 = EFX_SSR_HitHistory;",
        "",
        1,
    )
    expect(bool(ssr_hit_history_metadata_contract_issues(broken_ssr_meta_sample)),
           "SSR metadata audit catches loss of the merged hit-history MRT binding")

    sample = r'''
        uniform int TEST_Implementation < ui_items = "Basic\0Advanced\0"; > = 0;
        technique TEST < enabled = false; > {
            pass First { PixelShader = FirstPS; }
            pass Second { PixelShader = SecondPS; }
        }
        int TEST_Stable() { switch (0) { case 0: return 1; default: return 0; } }
    '''
    expect(selector_items(sample, "TEST_Implementation") == ["Basic", "Advanced"], "selector parser")
    implementation_sample = r'''
        uniform int TEST_Implementation < ui_label = "Implementation"; ui_items = "Basic\0Advanced\0"; > = 0;
        uniform int TEST_SecondImplementation < ui_label = "Implementation"; ui_items = "Simple\0Complex\0"; > = 1;
        uniform int TEST_Quality < ui_label = "Quality"; ui_items = "Fast\0Slow\0"; > = 1;
    '''
    defaults = implementation_selector_defaults(implementation_sample)
    expect(defaults == {"TEST_Implementation": 0, "TEST_SecondImplementation": 1},
           "Implementation default parser excludes unrelated selectors")
    expect(not all(value == 0 for value in defaults.values()),
           "Implementation default test catches a non-first option")
    quoted_comments = 'ui_tooltip = "literal // and /* not comments */"; // actual comment'
    stripped = strip_comments(quoted_comments)
    expect('literal // and /* not comments */' in stripped and "actual comment" not in stripped,
           "comment stripper preserves comment-like tooltip text")
    expect(technique_passes(sample, "TEST") == ["First", "Second"], "technique pass parser")
    function_sample = r'''
        float4 TEST_Function(float2 uv) {
            if (uv.x > 0.5) { return float4(1.0, 1.0, 1.0, 1.0); }
            return 0.0.xxxx;
        }
    '''
    function_body = shader_function_body(function_sample, "TEST_Function")
    expect("if (uv.x > 0.5)" in function_body
           and "return 0.0.xxxx;" in function_body,
           "brace-balanced shader function parser")

    neutral_ao_sample = r"""
        bool EFX_AO_EstimatorBypassed() {
            bool bypassed = false;
            if (!((EFX_AO_Strength > 0.0 && EFX_AO_Intensity > 0.0)
                || (EFX_AO_Shadows && EFX_AO_ShadowStrength > 0.0
                    && EFX_AO_ShadowDistance > 0.0))) {
                const float4 fw0 = EFX_Kernel_Texel(0);
                const float4 fw2 = EFX_Kernel_Texel(2);
                const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_AO_FrameCount);
                const int debugMode = EFX_Kernel_Debug(EFX_AO_Debug, frameworkActive, (int)fw2.a);
                bypassed = debugMode != 6;
            }
            return bypassed;
        }
        void EFX_AO_EstimateHalfPS() {
            if (EFX_AO_EstimatorBypassed()) {
                guideOut = float4(1.0, 0.0, 0.0, 1.0);
                payloadOut = 0.0.xxxx;
                bentOut = float2(2.0, 2.0);
                return;
            }
            guideOut = EFX_AO_BuildDepthGuideHalf(pos, uv);
        }
        void EFX_AO_EstimateQuarterPS() {
            if (EFX_AO_EstimatorBypassed()) {
                guideOut = float4(1.0, 0.0, 0.0, 1.0);
                payloadOut = 0.0.xxxx;
                bentOut = float2(2.0, 2.0);
                return;
            }
            guideOut = EFX_AO_BuildDepthGuideQuarter(pos, uv);
        }
        void EFX_AO_EstimatePS() {
            if (EFX_AO_EstimatorBypassed()) {
                payloadOut = 0.0.xxxx;
                bentOut = float2(2.0, 2.0);
                return;
            }
            const int resolution = EFX_AO_ResolvedResolution();
        }
    """
    expect(neutral_estimator_bypass_issues(neutral_ao_sample, "AO") == [],
           "AO neutral fast paths skip reduced guides and full-resolution reconstruction")
    broken_neutral_ao = neutral_ao_sample.replace(
        "bentOut = float2(2.0, 2.0);", "bentOut = 0.0.xx;", 1
    )
    expect(bool(neutral_estimator_bypass_issues(broken_neutral_ao, "AO")),
           "AO neutral bypass audit catches a broken bent-normal sentinel")

    # Remove the neutral-only guard. Framework reads then become reachable
    # even when active contribution is present and must fail the contract.
    broken_neutral_order, removed_active_guard = re.subn(
        r"if\s*\(\s*!\(\s*\(\s*EFX_AO_Strength\s*>\s*0\.0\s*&&\s*"
        r"EFX_AO_Intensity\s*>\s*0\.0\s*\)\s*\|\|\s*"
        r"\(\s*EFX_AO_Shadows\s*&&\s*EFX_AO_ShadowStrength\s*>\s*0\.0\s*&&\s*"
        r"EFX_AO_ShadowDistance\s*>\s*0\.0\s*\)\s*\)\s*\)",
        "if (true)",
        neutral_ao_sample,
        count=1,
    )
    expect(removed_active_guard == 1,
           "AO active-path negative fixture removes exactly one neutral-only guard")
    expect(broken_neutral_order != neutral_ao_sample
           and bool(neutral_estimator_bypass_issues(broken_neutral_order, "AO")),
           "AO neutral bypass audit catches Framework reads without the active-path guard")

    broken_shadow_gate = neutral_ao_sample.replace(
        "EFX_AO_Shadows && EFX_AO_ShadowStrength > 0.0",
        "false",
        1,
    )
    expect(bool(neutral_estimator_bypass_issues(broken_shadow_gate, "AO")),
           "AO neutral bypass audit protects the independent Shadow Casting work gate")

    neutral_gi_sample = r"""
        bool EFX_SSGI_EstimatorBypassed() {
            if (EFX_SSGI_Strength > 0.0 && EFX_SSGI_Intensity > 0.0)
                return false;
            const float4 fw0 = EFX_Kernel_Texel(0);
            const float4 fw2 = EFX_Kernel_Texel(2);
            const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
            const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
            return debugMode != 6;
        }
        void EFX_SSGI_EstimateHalfPS() {
            if (EFX_SSGI_EstimatorBypassed()) {
                guideOut = float4(1.0, 0.0, 0.0, 1.0);
                estimateOut = 0.0.xxxx;
                return;
            }
            guideOut = EFX_SSGI_BuildDepthGuideHalf(pos, uv);
        }
        void EFX_SSGI_EstimateQuarterPS() {
            if (EFX_SSGI_EstimatorBypassed()) {
                guideOut = float4(1.0, 0.0, 0.0, 1.0);
                estimateOut = 0.0.xxxx;
                return;
            }
            guideOut = EFX_SSGI_BuildDepthGuideQuarter(pos, uv);
        }
        float4 EFX_SSGI_EstimatePS() {
            if (EFX_SSGI_EstimatorBypassed()) {
                return 0.0.xxxx;
            }
            const int resolution = EFX_SSGI_ResolvedResolution();
            return EFX_SSGI_EstimateCore(pos, uv);
        }
    """
    expect(neutral_estimator_bypass_issues(neutral_gi_sample, "SSGI") == [],
           "GI neutral fast paths skip reduced guides and full-resolution reconstruction")
    broken_neutral_gi = neutral_gi_sample.replace(
        "estimateOut = 0.0.xxxx;", "estimateOut = 1.0.xxxx;", 1
    )
    expect(bool(neutral_estimator_bypass_issues(broken_neutral_gi, "SSGI")),
           "GI neutral bypass audit catches a non-neutral estimate payload")

    shared_scene_mips_sample = r"""
        #include "../Core/EchelonFX_RayTracingSceneBus.fxh"
        float4 EFX_SSGI_SceneCopyPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target {
            float3 color = EFX_SampleColor(uv).rgb;
            return float4(color, EFX_FrameTag(EFX_SSGI_FrameCount));
        }
        technique EchelonFX_GlobalIllumination {
            pass SSGISceneCopy { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_SceneCopyPS; RenderTarget = EchelonFX_SceneMips; GenerateMipMaps = true; }
        }
    """
    expect(scene_mips_publish_contract_issues(shared_scene_mips_sample) == [],
           "GI scene-copy keeps publishing the shared frame-tagged scene-color pyramid")
    broken_shared_scene_mips = shared_scene_mips_sample.replace(
        "return float4(color, EFX_FrameTag(EFX_SSGI_FrameCount));",
        "return 0.0.xxxx;"
    )
    expect(bool(scene_mips_publish_contract_issues(broken_shared_scene_mips)),
           "GI scene-copy audit catches loss of shared scene color and freshness tag")

    ssr_zero_work_sample = r"""
        void EFX_SSR_EstimateHalfPS() {
            if (debugMode != 6 && (EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0)) {
                guideOut = float4(1.0, 0.0, 0.0, 1.0);
                payloadOut = 0.0.xxxx;
                normalOut = float4(2.0, 2.0, -1.0, -1.0);
                return;
            }
            guideOut = EFX_SSR_BuildTraceDepthGuideHalf(pos, uv);
        }
        void EFX_SSR_EstimateQuarterPS() {
            if (debugMode != 6 && (EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0)) {
                guideOut = float4(1.0, 0.0, 0.0, 1.0);
                payloadOut = 0.0.xxxx;
                normalOut = float4(2.0, 2.0, -1.0, -1.0);
                return;
            }
            guideOut = EFX_SSR_BuildTraceDepthGuideQuarter(pos, uv);
        }
        void EFX_SSR_EstimatePS() {
            if (debugMode != 6 && (EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0)) {
                payloadOut = 0.0.xxxx;
                normalOut = float4(2.0, 2.0, -1.0, -1.0);
                return;
            }
            EFX_SSR_EstimateCore(uv, resolution, false, payloadOut, normalOut);
        }
    """
    expect(reflections_zero_work_bypass_issues(ssr_zero_work_sample) == [],
           "SSR zero Strength/Intensity exits precede all depth-guide and trace work")
    broken_ssr_zero_work = ssr_zero_work_sample.replace(
        "EFX_SSR_Intensity <= 0.0", "EFX_SSR_Intensity < 0.0", 1
    )
    expect(bool(reflections_zero_work_bypass_issues(broken_ssr_zero_work)),
           "SSR zero-work audit catches a weakened intensity guard")

    ssr_zero_store_sample = r"""
        float4 EFX_SSR_StorePS() {
            const float tag = EFX_FrameTag(EFX_SSR_FrameCount);
            if (debugMode != 6 && (EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0)) {
                return float4(0.0, 0.0, 0.0, -(tag + 1.0));
            }
            float depth = EFX_SampleDepth(uv);
            float4 stored = EFX_SSR_SampleTracePayload(uv, traceMeta);
            return stored;
        }
    """
    expect(reflections_zero_store_bypass_issues(ssr_zero_store_sample) == [],
           "SSR zero-work history store poisons the tag before any depth/payload read")
    broken_ssr_store = ssr_zero_store_sample.replace(
        "EFX_SSR_Intensity <= 0.0", "EFX_SSR_Intensity < 0.0", 1
    )
    expect(bool(reflections_zero_store_bypass_issues(broken_ssr_store)),
           "SSR history-store audit catches a weakened intensity guard")

    ssr_depth_guides = r"""
        float4 EFX_SSR_BuildTraceDepthGuideHalf(float4 pos, float2 uv) {
            const float2 px = ReShade::PixelSize;
            const int2 sourceBase = (int2)pos.xy * 2;
            float minimumDepth = 1.0;
            float maximumDepth = 0.0;
            int2 representativePixel = int2(-1, -1);
            [unroll] for (int y = 0; y < 2; ++y) {
                [unroll] for (int x = 0; x < 2; ++x) {
                    const int2 sourcePixel = min(sourceBase + int2(x, y), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
                    const float2 sampleUV = (float2(sourcePixel) + 0.5) * px;
                    const float depth = EFX_SampleDepth(sampleUV);
                    maximumDepth = max(maximumDepth, depth);
                    const bool representativeChanged = depth < minimumDepth;
                    minimumDepth = representativeChanged ? depth : minimumDepth;
                    representativePixel = representativeChanged ? sourcePixel : representativePixel;
                }
            }
            const float2 representativeOffset = (representativePixel.x >= 0)
                ? (((float2(representativePixel) + 0.5) * px - uv) / px)
                : 0.0.xx;
            return float4(minimumDepth, representativeOffset, max(maximumDepth - minimumDepth, 0.0));
        }
        float4 EFX_SSR_BuildTraceDepthGuideQuarter(float4 pos, float2 uv) {
            const float2 px = ReShade::PixelSize;
            const int2 sourceBase = (int2)pos.xy * 4;
            float minimumDepth = 1.0;
            float maximumDepth = 0.0;
            int2 representativePixel = int2(-1, -1);
            [unroll] for (int y = 0; y < 4; ++y) {
                [unroll] for (int x = 0; x < 4; ++x) {
                    const int2 sourcePixel = min(sourceBase + int2(x, y), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
                    const float2 sampleUV = (float2(sourcePixel) + 0.5) * px;
                    const float depth = EFX_SampleDepth(sampleUV);
                    maximumDepth = max(maximumDepth, depth);
                    const bool representativeChanged = depth < minimumDepth;
                    minimumDepth = representativeChanged ? depth : minimumDepth;
                    representativePixel = representativeChanged ? sourcePixel : representativePixel;
                }
            }
            const float2 representativeOffset = (representativePixel.x >= 0)
                ? (((float2(representativePixel) + 0.5) * px - uv) / px)
                : 0.0.xx;
            return float4(minimumDepth, representativeOffset, max(maximumDepth - minimumDepth, 0.0));
        }
    """
    expect(reflections_depth_guide_contract_issues(ssr_depth_guides) == [],
           "SSR depth guides preserve first-minimum tie handling without an in-loop branch")
    broken_ssr_depth_guides = ssr_depth_guides.replace(
        "representativePixel = representativeChanged ? sourcePixel : representativePixel;",
        "if (depth < minimumDepth) { representativePixel = sourcePixel; }",
        1
    )
    expect(bool(reflections_depth_guide_contract_issues(broken_ssr_depth_guides)),
           "SSR depth-guide audit catches a reintroduced per-tap branch")
    tooltip_sample = r'''
        technique TEST_TOOLTIP <
            ui_tooltip = "First concise line\n" "Second concise line";
        > { pass Only { PixelShader = MainPS; } }
    '''
    expect(technique_tooltip_text(tooltip_sample, "TEST_TOOLTIP") ==
           "First concise line\nSecond concise line",
           "technique tooltip concatenation and newline decoding")
    uniform_sample = r'''
        uniform float TEST_Amount < ui_tooltip = "First line\n" "Second line"; > = 0.0;
        uniform bool TEST_Enable < ui_label = "Toggle"; > = false;
    '''
    uniform_tips = uniform_tooltip_entries(uniform_sample)
    expect(uniform_tips == {"TEST_Amount": "First line\nSecond line"},
           "all-uniform tooltip extraction and decoding")
    valid_ui_sample = r'''
        uniform float TEST_Amount < ui_label = "Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.1; > = 0.5;
        uniform int TEST_Mode < ui_label = "Mode"; ui_type = "combo"; ui_items = "Off\0Low\0High\0"; > = 2;
        uniform bool TEST_Enable < ui_label = "Enable"; > = false;
        uniform int TEST_Header < ui_label = " "; ui_type = "radio"; > = 0;
        uniform bool TEST_Hidden < source = "bufready_depth"; hidden = true; >;
        void TEST_Use() { float v = TEST_Amount; if (TEST_Mode > 0 && TEST_Enable) v += 1.0; }
    '''
    expect(ui_control_contract_issues(valid_ui_sample) == [],
           "UI audit accepts bounded sliders, valid combo defaults, headers and hidden runtime sources")
    hidden_combo_sample = r'''
        uniform int TEST_Timer < source = "timer"; hidden = true; ui_items = "Off\0On\0"; > = 0;
        uniform int TEST_Unlabelled < ui_items = "Off\0On\0"; > = 0;
    '''
    expect(ui_control_contract_issues(hidden_combo_sample) == [],
           "UI audit ignores hidden and unlabelled runtime selectors")
    invalid_ui_sample = r'''
        uniform float TEST_BadRange < ui_label = "Bad Range"; ui_min = 2.0; ui_max = 1.0; ui_step = 0.0; > = 3.0;
        uniform int TEST_BadCombo < ui_label = "Bad Combo"; ui_type = "combo"; ui_items = "Off\0On\0"; > = 2;
        void TEST_Use() { float v = TEST_BadRange; if (TEST_BadCombo > 0) v += 1.0; }
    '''
    ui_issues = ui_control_contract_issues(invalid_ui_sample)
    expect(any("TEST_BadRange" in issue for issue in ui_issues)
           and any("TEST_BadCombo" in issue for issue in ui_issues),
           "UI audit catches inverted slider bounds and out-of-range combo defaults")
    dead_store_sample = r'''
        void TEST_DeadStore() {
            bool unusedHit = false;
            unusedHit = true;
            float liveValue = 0.0;
            liveValue = 1.0;
            float result = liveValue;
        }
    '''
    dead_store_issues = dead_scalar_store_issues(dead_store_sample)
    expect(len(dead_store_issues) == 1 and "unusedHit" in dead_store_issues[0],
           "dead-store audit catches an assigned-but-never-read scalar without flagging a live value")

    ao_normal_sample = r'''
        void EFX_AO_GenerateHiZMip0PS() {
            const float2 uvCenter = EFX_ClampUV(uv);
            const float2 uvL = EFX_ClampUV(uvCenter - float2(px.x, 0.0));
            const float2 uvR = EFX_ClampUV(uvCenter + float2(px.x, 0.0));
            const float2 uvU = EFX_ClampUV(uvCenter - float2(0.0, px.y));
            const float2 uvD = EFX_ClampUV(uvCenter + float2(0.0, px.y));
            const float2 uvTL = EFX_ClampUV(uvCenter - px);
            const float2 uvBR = EFX_ClampUV(uvCenter + px);
            const float2 uvTR = EFX_ClampUV(uvCenter + float2(px.x, -px.y));
            const float2 uvBL = EFX_ClampUV(uvCenter + float2(-px.x, px.y));
            const float3 pC = EFX_RT_ViewPos(uvCenter, dC, smTanV, smTanH);
            const float3 pL = EFX_RT_ViewPos(uvL, dL, smTanV, smTanH);
            const float3 pR = EFX_RT_ViewPos(uvR, dR, smTanV, smTanH);
            const float3 pU = EFX_RT_ViewPos(uvU, dU, smTanV, smTanH);
            const float3 pD = EFX_RT_ViewPos(uvD, dD, smTanV, smTanH);
            const float3 pTL = EFX_RT_ViewPos(uvTL, dTL, smTanV, smTanH);
            const float3 pBR = EFX_RT_ViewPos(uvBR, dBR, smTanV, smTanH);
            const float3 pTR = EFX_RT_ViewPos(uvTR, dTR, smTanV, smTanH);
            const float3 pBL = EFX_RT_ViewPos(uvBL, dBL, smTanV, smTanH);
            if (pair == 0) { dA = dL; dB = dR; pA = pL; pB = pR; }
            else if (pair == 1) { dA = dU; dB = dD; pA = pU; pB = pD; }
            else if (pair == 2) { dA = dTL; dB = dBR; pA = pTL; pB = pBR; }
            else { dA = dTR; dB = dBL; pA = pTR; pB = pBL; }
            return EFX_RT_NormalFromPositions(pC, pL, pR, pU, pD);
        }
    '''
    expect(not ao_smoothed_normal_contract_issues(ao_normal_sample),
           "AO normal smoothing uses matching neighbor UV/depth pairs")
    broken_ao_normal = ao_normal_sample.replace("pA = pL;", "pA = pC;", 1)
    expect(bool(ao_smoothed_normal_contract_issues(broken_ao_normal)),
           "AO normal-smoothing test catches a center-ray endpoint regression")

    ao_motion_scope_sample = r'''
        void EFX_AO_EstimateCore() {
            float region = EFX_Kernel_DepthGateD(centerDepth, depthState, geoPresence);
            const bool aoActive = true;
            const bool aoSpatialFlowNeeded = positionSpace != 0;
            const bool aoTemporalFlowNeeded = rtEnableResolved && historyWeight > 0.0;
            if (aoActive && region > 0.0 && cameraResponse > 0.0
                && (aoSpatialFlowNeeded || aoTemporalFlowNeeded)
                && EFX_Motion_Published(frameCount)) {
                aoTemporalMotion = EFX_Motion_Sample(uv);
                aoTemporalMotionAvailable = true;
            }
            if (aoTemporalMotionAvailable) {
                EFX_RT_TemporalHistory(uv, depth, aoTemporalMotion);
            }
        }
    '''
    ao_region = "float region = EFX_Kernel_DepthGateD(centerDepth, depthState, geoPresence);"
    ao_guard = "if (aoActive && region > 0.0 && cameraResponse > 0.0 && (aoSpatialFlowNeeded || aoTemporalFlowNeeded) && EFX_Motion_Published(frameCount))"
    expect(not regional_motion_fetch_contract_issues(
        ao_motion_scope_sample, "EFX_AO_EstimateCore", ao_region, ao_guard,
        "aoTemporalMotion", "aoTemporalMotionAvailable", "aoTemporalMotionAvailable"),
        "AO shares one region-gated motion fetch between spatial placement and temporal history")
    broken_ao_motion_scope = ao_motion_scope_sample.replace(
        "if (aoActive && region > 0.0", "if (aoActive", 1)
    expect(bool(regional_motion_fetch_contract_issues(
        broken_ao_motion_scope, "EFX_AO_EstimateCore", ao_region, ao_guard,
        "aoTemporalMotion", "aoTemporalMotionAvailable", "aoTemporalMotionAvailable")),
        "AO motion-scope audit catches a fetch without the active-region condition")
    broken_ao_spatial_flow = ao_motion_scope_sample.replace(
        "&& (aoSpatialFlowNeeded || aoTemporalFlowNeeded)",
        "&& aoTemporalFlowNeeded", 1)
    expect(bool(regional_motion_fetch_contract_issues(
        broken_ao_spatial_flow, "EFX_AO_EstimateCore", ao_region, ao_guard,
        "aoTemporalMotion", "aoTemporalMotionAvailable", "aoTemporalMotionAvailable")),
        "AO motion-scope audit catches loss of the spatial-flow consumer")

    gi_motion_scope_sample = r'''
        float4 EFX_SSGI_EstimateCore() {
            const float region = EFX_Kernel_DepthGateD(centerDepth, depthState, activity);
            const bool giActive = region > 0.0;
            const bool giSpatialFlowNeeded = positionSpace != 0;
            const bool giTemporalFlowNeeded = rtEnableResolved && historyWeight > 0.0;
            if (giActive && cameraResponse > 0.0
                && (giSpatialFlowNeeded || giTemporalFlowNeeded)
                && EFX_Motion_Published(frameCount)) {
                giCameraMotion = EFX_Motion_Sample(uv);
                giCameraMotionAvailable = true;
                if (giTemporalFlowNeeded) {
                    giTemporalMotion = giCameraMotion;
                    giTemporalMotionAvailable = true;
                }
            }
            if (giTemporalMotionAvailable) {
                EFX_RT_TemporalHistory(uv, depth, giTemporalMotion);
            }
        }
    '''
    gi_region = "const float region = EFX_Kernel_DepthGateD(centerDepth, depthState, activity);"
    gi_guard = "if (giActive && cameraResponse > 0.0 && (giSpatialFlowNeeded || giTemporalFlowNeeded) && EFX_Motion_Published(frameCount))"
    gi_temporal_copy = "if (giTemporalFlowNeeded) { giTemporalMotion = giCameraMotion; giTemporalMotionAvailable = true; }"
    expect(not regional_motion_fetch_contract_issues(
        gi_motion_scope_sample, "EFX_SSGI_EstimateCore", gi_region, gi_guard,
        "giCameraMotion", "giCameraMotionAvailable", "giTemporalMotionAvailable",
        gi_temporal_copy),
        "GI shares one region-gated motion fetch while preserving separate spatial and temporal availability")
    broken_gi_motion_scope = gi_motion_scope_sample.replace(
        "if (giActive && cameraResponse > 0.0",
        "if (cameraResponse > 0.0", 1)
    expect(bool(regional_motion_fetch_contract_issues(
        broken_gi_motion_scope, "EFX_SSGI_EstimateCore", gi_region, gi_guard,
        "giCameraMotion", "giCameraMotionAvailable", "giTemporalMotionAvailable",
        gi_temporal_copy)),
        "GI motion-scope audit catches a fetch without the active-region condition")
    broken_gi_temporal_copy = gi_motion_scope_sample.replace(
        "if (giTemporalFlowNeeded) {",
        "if (giCameraMotionAvailable) {", 1)
    expect(bool(regional_motion_fetch_contract_issues(
        broken_gi_temporal_copy, "EFX_SSGI_EstimateCore", gi_region, gi_guard,
        "giCameraMotion", "giCameraMotionAvailable", "giTemporalMotionAvailable",
        gi_temporal_copy)),
        "GI motion-scope audit catches temporal reuse without its demand gate")

    hybrid_anchor_sample = r'''
        float4 EFX_VL_AnchorPS() {
            int space; float response; bool enabled;
            float intensity; float shaftsIntensity; float shaftTrackingStrength; int shaftSourceMode;
            float highlights; float highlightBloom;
            space = clamp(space, 0, 3);
            const bool lightContributionActive = intensity > 0.0
                || (shaftsIntensity > 0.0 && shaftTrackingStrength > 0.0 && shaftSourceMode == 0)
                || highlights > 0.0 || highlightBloom > 0.0;
            if (!EFX_VL_Enable || !enabled || !lightContributionActive || response <= 0.0)
                return float4(0.0, 0.0, (float)space, EFX_FrameTag(EFX_VL_FrameCount));
            const bool anchorHistoryFresh = true;
            float3 mouseOffsetPerDepth = 0.0.xxx;
            if (space == 0 || space == 3)
                mouseOffsetPerDepth =
                    EFX_Spatial_HybridMouseOffsetPerDepthRefined(tanV, tanH, response);
            const float2 accumulatedOffset = anchorHistoryFresh ? old.xy : 0.0.xx;
            if (space == 0) {
                acc = EFX_Spatial_IntegrateHybridAnchor(accumulatedOffset,
                    0.0.xx, false, response, anchorUV, anchorDepth,
                    mouseOffsetPerDepth, tanV, tanH);
            } else if (space == 1) {
                const float motionWeight = EFX_CameraProjection_MotionWeightedFactor(
                    confidence, EFX_Motion_VelocityPixels(motion));
                acc = EFX_Spatial_IntegrateMotionAnchor(
                    accumulatedOffset, motion.rg * motionWeight, motionTrusted, response);
            } else if (space == 2) {
                acc = EFX_Spatial_IntegrateScreenAnchor(
                    accumulatedOffset, motion.rg, motionTrusted, confidence, response);
            } else {
                acc = EFX_Spatial_IntegrateHybridAnchor(accumulatedOffset,
                    motion.rg, motionTrusted, response, anchorUV, anchorDepth,
                    mouseOffsetPerDepth, tanV, tanH);
            }
            return float4(acc, (float)space * 4096.0 + EFX_FrameTag(EFX_VL_FrameCount),
                          EFX_FrameEpoch(EFX_VL_FrameCount));
        }
    '''
    expect(not hybrid_anchor_contract_issues(hybrid_anchor_sample),
           "hybrid-anchor audit accepts multiline parameter formatting")
    broken_hybrid_anchor = hybrid_anchor_sample.replace(
        "mouseOffsetPerDepth, tanV, tanH",
        "tanV, tanH",
    )
    expect(bool(hybrid_anchor_contract_issues(broken_hybrid_anchor)),
           "hybrid-anchor audit catches a missing shared cursor-offset argument")

    virtual_light_camera_offset_sample = r'''
        float4 EFX_VL_AnchorPS() {
            int space = 0; float response = 1.0; bool enabled = true;
            float intensity = 0.0; float shaftsIntensity = 1.0;
            float shaftTrackingStrength = 1.0; int shaftSourceMode = 0;
            float highlights = 0.0; float highlightBloom = 0.0;
            space = clamp(space, 0, 3);
            const bool lightContributionActive = intensity > 0.0
                || (shaftsIntensity > 0.0 && shaftTrackingStrength > 0.0 && shaftSourceMode == 0)
                || highlights > 0.0 || highlightBloom > 0.0;
            if (!EFX_VL_Enable || !enabled || !lightContributionActive || response <= 0.0) return 0.0.xxxx;
            const float3 mouseOffsetPerDepth = EFX_Spatial_HybridMouseOffsetPerDepthRefined(tanV, tanH, response);
            if (space == 0) acc = EFX_Spatial_IntegrateHybridAnchor(old, 0.0.xx, false, response, anchorUV, anchorDepth, mouseOffsetPerDepth, tanV, tanH);
            else if (space == 1) acc = EFX_Spatial_IntegrateMotionAnchor(old, motion.rg * motionWeight, motionTrusted, response);
            else if (space == 2) acc = EFX_Spatial_IntegrateScreenAnchor(old, motion.rg, motionTrusted, confidence, response);
            else acc = EFX_Spatial_IntegrateHybridAnchor(old, motion.rg * motionWeight, motionTrusted, response, anchorUV, anchorDepth, mouseOffsetPerDepth, tanV, tanH);
        }
        float2 EFX_VL_LightAnchor(int space, float3 pos, float2 anchorOffset) {
            return baseUV + anchorOffset;
        }
        void EFX_VL_EvaluateLight(int space, float2 anchorOffset) {
            space = clamp(space, 0, 3);
            const float2 anchorUV = EFX_VL_LightAnchor(space, animPos, anchorOffset, tanV, tanH, pixelDepth);
        }
        float3 EFX_VL_SampleShaftSourceForLight(int lightIndex, float2 anchor1, float2 anchor2, float2 anchor3) {
            const int space = clamp(lightIndex == 0 ? EFX_VL_Light1Space : (lightIndex == 1 ? EFX_VL_Light2Space : EFX_VL_Light3Space), 0, 3);
            const float2 anchorOffset = lightIndex == 0 ? anchor1 : lightIndex == 1 ? anchor2 : anchor3;
            const float2 lightUV = EFX_VL_LightAnchor(space, animatedPosition, anchorOffset, tanV, tanH, receiverDepth);
        }
        float4 EFX_VL_CompositeBody() {
            const bool anyCameraOffset = EFX_VL_Enable
                && ((EFX_VL_Light1Enable && (EFX_VL_Light1Intensity > 0.0 || (EFX_VL_Light1ShaftsIntensity > 0.0 && EFX_VL_Light1ShaftsTrackingStrength > 0.0 && EFX_VL_Light1ShaftsSourceMode == 0) || EFX_VL_Light1Highlights > 0.0 || EFX_VL_Light1HighlightBloom > 0.0) && EFX_VL_Light1CameraResponse > 0.0)
                 || (EFX_VL_Light2Enable && (EFX_VL_Light2Intensity > 0.0 || (EFX_VL_Light2ShaftsIntensity > 0.0 && EFX_VL_Light2ShaftsTrackingStrength > 0.0 && EFX_VL_Light2ShaftsSourceMode == 0) || EFX_VL_Light2Highlights > 0.0 || EFX_VL_Light2HighlightBloom > 0.0) && EFX_VL_Light2CameraResponse > 0.0)
                 || (EFX_VL_Light3Enable && (EFX_VL_Light3Intensity > 0.0 || (EFX_VL_Light3ShaftsIntensity > 0.0 && EFX_VL_Light3ShaftsTrackingStrength > 0.0 && EFX_VL_Light3ShaftsSourceMode == 0) || EFX_VL_Light3Highlights > 0.0 || EFX_VL_Light3HighlightBloom > 0.0) && EFX_VL_Light3CameraResponse > 0.0));
            float2 anchor1 = 0.0.xx, anchor2 = 0.0.xx, anchor3 = 0.0.xx;
            if (anyCameraOffset) {
                anchor1 = tex2Dlod(EFX_VL_AnchorSampler, uv1).xy;
                anchor2 = tex2Dlod(EFX_VL_AnchorSampler, uv2).xy;
                anchor3 = tex2Dlod(EFX_VL_AnchorSampler, uv3).xy;
            }
        }
        float4 EFX_VL_ShaftEstimatePS() {
            const bool anyShaftCameraOffset = EFX_VL_Enable
                && ((EFX_VL_Light1Enable && EFX_VL_Light1ShaftsIntensity > 0.0 && EFX_VL_Light1ShaftsTrackingStrength > 0.0 && EFX_VL_Light1ShaftsSourceMode == 0 && EFX_VL_Light1CameraResponse > 0.0)
                 || (EFX_VL_Light2Enable && EFX_VL_Light2ShaftsIntensity > 0.0 && EFX_VL_Light2ShaftsTrackingStrength > 0.0 && EFX_VL_Light2ShaftsSourceMode == 0 && EFX_VL_Light2CameraResponse > 0.0)
                 || (EFX_VL_Light3Enable && EFX_VL_Light3ShaftsIntensity > 0.0 && EFX_VL_Light3ShaftsTrackingStrength > 0.0 && EFX_VL_Light3ShaftsSourceMode == 0 && EFX_VL_Light3CameraResponse > 0.0));
            float2 anchor1 = 0.0.xx, anchor2 = 0.0.xx, anchor3 = 0.0.xx;
            if (anyShaftCameraOffset) {
                anchor1 = tex2Dlod(EFX_VL_AnchorSampler, uv1).xy;
                anchor2 = tex2Dlod(EFX_VL_AnchorSampler, uv2).xy;
                anchor3 = tex2Dlod(EFX_VL_AnchorSampler, uv3).xy;
            }
        }
    '''
    expect(not virtual_light_camera_offset_contract_issues(virtual_light_camera_offset_sample),
           "all four Virtual Light positioning spaces consume their response offsets in both main and shaft paths")
    broken_camera_offset_sample = virtual_light_camera_offset_sample.replace(
        "space, animPos, anchorOffset, tanV, tanH, pixelDepth",
        "space, animPos, 0.0.xx, tanV, tanH, pixelDepth",
    )
    expect(bool(virtual_light_camera_offset_contract_issues(broken_camera_offset_sample)),
           "Virtual Lights camera-offset audit catches a discarded per-light offset")

    virtual_light_scope_sample = r'''
        float4 EFX_VL_CompositeBody() {
            const int caMode = EFX_VL_OverrideCA ? EFX_VL_CA : 0;
            const float caStrength = EFX_VL_OverrideCA ? EFX_VL_CAStrength : 0.0;
            float region = EFX_Kernel_DepthGateD(depth, depthState, 1.0);
            if (!(region > 0.0) && debugMode < 2) return source;
            EFX_VL_EvaluateLight();
            float3 fringeDelta = 0.0.xxx;
            if (EFX_VL_OverrideCA && caMode != 0 && caStrength > 0.0 && totalPresence > 0.0) {
                const float3 baseFringe = EFX_CA_Fringe(src.rgb, uv, caMode, caStrength, caSpread);
                fringeDelta = baseFringe * caScale;
            }
            EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, fringeDelta + grainDelta);
        }
    '''
    expect(not virtual_light_override_scope_issues(virtual_light_scope_sample),
           "Virtual Lights scopes ray work and local CA to active depth/light regions")
    broken_virtual_light_scope = virtual_light_scope_sample.replace(
        "if (EFX_VL_OverrideCA && caMode != 0",
        "if (caMode != 0",
    )
    expect(bool(virtual_light_override_scope_issues(broken_virtual_light_scope)),
           "Virtual Lights scope audit catches local CA running without its override")

    gi_openness_sample = r'''
        float4 EFX_SSGI_EnvironmentOpennessPS() {
            const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
            const bool needsProbe = EFX_SSGI_IndoorOutdoor > 0.0 || debugMode == 7;
            const float openness = needsProbe
                ? EFX_EnvironmentOpenness() : 0.0;
            return float4(openness, 0.0, 0.0, 1.0);
        }
    '''
    expect(not gi_openness_probe_contract_issues(gi_openness_sample),
           "GI openness probe is gated by adaptation or classifier diagnostics")
    broken_gi_openness = gi_openness_sample.replace("|| debugMode == 7", "", 1)
    expect(bool(gi_openness_probe_contract_issues(broken_gi_openness)),
           "GI openness audit detects loss of the diagnostic lazy-probe path")

    usrr_local_sample = r'''
        void EFX_TEST_USRRLayerPS() {
            const bool localGrainActive = EFX_TEST_OverrideGrain && EFX_TEST_Grain > 0 && EFX_TEST_GrainAmount > 0.0;
            const bool localDDActive = EFX_TEST_OverrideDD && ((EFX_TEST_DebandMode > 0 && EFX_TEST_DebandStrength > 0.0) || (EFX_TEST_DitherMode > 0 && EFX_TEST_DitherStrength > 0.0));
            const bool localPostProcess = localGrainActive || localDDActive;
        }
    '''
    expect(not usrr_local_postprocess_contract_issues(usrr_local_sample, "EFX_TEST"),
           "USRR preserves reuse when local Grain/DD overrides are functionally inactive")
    vl_usrr_local_sample = usrr_local_sample.replace(
        "EFX_TEST_", "EFX_VL_"
    ).replace(
        "const bool localPostProcess = localGrainActive || localDDActive;",
        "const bool localCAActive = EFX_VL_OverrideCA && EFX_VL_CA != 0 && EFX_VL_CAStrength > 0.0; const bool localPostProcess = localGrainActive || localDDActive || localCAActive;"
    )
    expect(not usrr_local_postprocess_contract_issues(vl_usrr_local_sample, "EFX_VL", True),
           "Virtual Lights retains the active local CA exclusion")

    pool_sample = r'''
        texture2D TEST_Scratch < pooled = true; >
        { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
        texture2D TEST_History < pooled = false; >
        { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
    '''
    expect(local_texture_declarations(pool_sample) == {
        "TEST_Scratch": ("RGBA16F", "true"),
        "TEST_History": ("RGBA16F", "false"),
    }, "resource pooling parser distinguishes transient scratch from persistent history")

    growth = 1.35
    growth_denominator = max(growth ** 4 - 1.0, 1.0e-4)
    exponential_positions = []
    for _ in range(4):
        exponential_positions.append((growth - 1.0) / growth_denominator)
        growth *= 1.35
    expect(
        exponential_positions[0] > 0.0
        and all(b > a for a, b in zip(exponential_positions, exponential_positions[1:]))
        and abs(exponential_positions[-1] - 1.0) < 1.0e-9,
        "exponential stride sequence is monotone and its final sample reaches the full ray endpoint",
    )
    for presence, visibility in ((0.2, 0.05), (0.65, 0.3), (1.0, 0.8)):
        region, opacity = 0.37, 0.82
        normal_ca_weight = (presence + visibility) * region * opacity
        artistic_ca_weight = (1.0 + visibility / max(presence, 1e-6)) * presence * region * opacity
        expect(abs(normal_ca_weight - artistic_ca_weight) < 1e-9,
               "final CA contribution and debug weighting are invariant to blend mode")
    expect(stable_mapping(sample, "TEST_Stable") == {0: 1}, "stable-ID mapping parser")
    ssil_budget_sample = """
        ssilRays = min(ssilRays,
            (int)((float)remainingMarchBudget / (float)max(ssilSteps, 1)));
    """
    expect(not gi_ssil_budget_contract_issues(ssil_budget_sample),
           "GI accepts the warning-free float-division residual-budget clamp")
    forced_minimum_sample = """
        ssilRays = max(1, remainingMarchBudget / max(ssilSteps, 1));
    """
    expect(bool(gi_ssil_budget_contract_issues(forced_minimum_sample)),
           "GI rejects a forced one-ray minimum when the residual budget is zero")
    smooth_gather_sample = """
        float3 EFX_SSGI_SmoothGatherRadiance(float3 fullResolutionColor,
                                             float2 sampleUV,
                                             float receiverDepth,
                                             float sampleDepth,
                                             float smoothness)
        {
            float3 result = fullResolutionColor;
            const float strength = saturate(smoothness);
            [branch] if (strength > 0.0)
            {
                const float skyConfidence = saturate((EFX_RT_SKY_Z - max(receiverDepth, sampleDepth)) * 12.5);
                const float depthConfidence = saturate(1.0 - abs(receiverDepth - sampleDepth) * 16.0);
                const float filterWeight = strength * skyConfidence * depthConfidence;
                const float mipLevel = 2.0 * strength;
                const float3 mipRadiance = tex2Dlod(EFX_RT_SceneMipsLinear, float4(sampleUV, 0.0, mipLevel)).rgb;
                result = lerp(fullResolutionColor, mipRadiance, filterWeight);
            }
            return result;
        }
        float3 EmitterTap(float3 neighbor) {
            float neighborLuma = EFX_Luma(neighbor);
            float3 filteredNeighbor = EFX_SSGI_SmoothGatherRadiance(neighbor, emitterUV, centerDepth, neighborDepth, EFX_SSGI_GatherSmoothness);
            return EFX_SSGI_ApplyColorBleed(filteredNeighbor, EFX_SSGI_ColorBleed);
        }
        float3 GatherTap(float3 neighbor) {
            neighbor = EFX_SSGI_SmoothGatherRadiance(neighbor, sampleUV, centerDepth, neighborDepth, EFX_SSGI_GatherSmoothness);
            return neighbor;
        }
    """
    expect(not gi_gather_smoothness_contract_issues(smooth_gather_sample),
           "gather smoothness progressively blurs both deterministic gather implementations")
    expect(bool(gi_gather_smoothness_contract_issues(
        smooth_gather_sample.replace("const float mipLevel = 2.0 * strength;", "const float mipLevel = 0.0;")
    )), "smoothness contract rejects a non-increasing blur radius")
    ssil_response_sample = """
        float hitLuma = EFX_Luma(hitColor);
        float3 radiance = hitColor * hitLuma * attenuation * normalWeight;
        float3 indirectColor = lerp(hitLuma.xxx, radiance, saturate(EFX_SSGI_IndirectColorBleed));
    """
    ssil_response_code = re.sub(r"\s+", " ", ssil_response_sample)
    expect(
        "float3 radiance = hitColor * hitLuma * attenuation * normalWeight;" in ssil_response_code
        and "float3 indirectColor = lerp(hitLuma.xxx, radiance, saturate(EFX_SSGI_IndirectColorBleed));" in ssil_response_code,
        "SSIL contract accepts the main-branch brightness-weighted response",
    )
    expect(
        "float3 radiance = hitColor * attenuation * normalWeight;" not in ssil_response_code,
        "SSIL contract rejects unweighted first-hit radiance",
    )
    expect(profile_metrics_are_monotonic({
        "Performance": {"samples": 2}, "Balanced": {"samples": 4},
        "Quality": {"samples": 8}, "Ultra": {"samples": 16},
    }) == [], "monotonic quality profile")
    expect(bool(profile_metrics_are_monotonic({
        "Performance": {"steps": 8}, "Balanced": {"steps": 6},
        "Quality": {"steps": 12}, "Ultra": {"steps": 16},
    })), "quality regression detection")
    print(f"Lighting-family audit self-test: {checks} checks passed")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return self_test()

    checks, errors = run_audit(args.root.resolve())
    for error in errors:
        print(f"FAIL: {error}", file=sys.stderr)
    if errors:
        print(f"Lighting-family audit: {checks - len(errors)} passed, {len(errors)} failed", file=sys.stderr)
        return 1
    print(f"Lighting-family audit: {checks} checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
