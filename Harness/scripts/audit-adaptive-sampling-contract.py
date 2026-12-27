#!/usr/bin/env python3
"""Audit shared adaptive-sampling and perceptual sample-budget contracts.

Checks lazy Framework control reads, the opt-in salience resource and bounded
sample-budget bias. This is a source-contract audit, not a GPU benchmark.
"""
from __future__ import annotations

import sys
from pathlib import Path


CONSUMERS = {
    "AmbientOcclusion": ("EFX_AO_OverrideAS", "budget"),
    "GlobalIllumination": ("EFX_SSGI_OverrideAS", "global-threshold"),
    "Reflections": ("EFX_SSR_OverrideAS", "budget"),
    "VirtualLights": ("EFX_VL_OverrideAS", "budget"),
    "VolumetricDust": ("EFX_Dust_OverrideAS", "budget"),
    "VolumetricFog": ("EFX_Fog_OverrideAS", "budget"),
}


def clamp(value: float, low: float, high: float) -> float:
    return min(max(value, low), high)


def resolve_threshold(override: bool, local: float, framework_active: bool, shared: float) -> float:
    """Mirror the source resolver's local/global threshold selection."""
    source = local if override or not framework_active else shared
    return clamp(source, 0.0, 0.25)


def needs_budget_texel(override: bool, framework_active: bool, adaptive_enabled: bool, policy: int) -> bool:
    """Only global policies 2/3 consume the shared minimum-budget channel."""
    return not override and framework_active and adaptive_enabled and policy >= 2


def resolve_perceptual_strength(
    override: bool, framework_active: bool, adaptive_enabled: bool, policy: int, strength: float
) -> float:
    """Mirror the shader: only inherited spatial/hybrid policies consume it."""
    if override or not framework_active or not adaptive_enabled or policy not in (1, 3):
        return 0.0
    return clamp(strength, 0.0, 1.0)


def perceptual_complexity(base: float, salience: float, strength: float) -> float:
    """Mirror the shader's bounded signed salience offset."""
    if strength <= 0.0:
        return base
    offset = (clamp(salience, 0.0, 1.0) - 0.5) * 0.75 * clamp(strength, 0.0, 1.0)
    return clamp(clamp(base, 0.0, 1.0) + offset, 0.0, 1.0)


def self_test() -> int:
    tests = [
        (resolve_threshold(False, 0.02, True, 0.00) == 0.00, "global zero threshold disables rejection"),
        (resolve_threshold(False, 0.02, True, 0.02) == 0.02, "global default threshold is preserved"),
        (resolve_threshold(False, 0.02, True, 0.25) == 0.25, "global maximum threshold is preserved"),
        (resolve_threshold(False, 0.02, True, 1.00) == 0.25, "out-of-range global threshold is clamped"),
        (resolve_threshold(False, 0.02, True, -1.00) == 0.00, "negative global threshold is clamped"),
        (resolve_threshold(True, 0.07, True, 0.02) == 0.07, "local override wins over global threshold"),
        (resolve_threshold(False, 0.07, False, 0.02) == 0.07, "framework-off fallback uses local threshold"),
        (not needs_budget_texel(False, True, False, 3), "global adaptive-off skips budget texel"),
        (not needs_budget_texel(False, True, True, 0), "Fixed Quality skips budget texel"),
        (not needs_budget_texel(False, True, True, 1), "Depth/Edge Adaptive skips budget floor"),
        (needs_budget_texel(False, True, True, 2), "Frame-Time Guard reads budget floor"),
        (needs_budget_texel(False, True, True, 3), "Hybrid Adaptive reads budget floor"),
        (not needs_budget_texel(True, True, True, 3), "local override skips global budget texel"),
        (not needs_budget_texel(False, False, True, 3), "framework-off path skips global budget texel"),
        (resolve_perceptual_strength(False, True, True, 1, 0.8) == 0.8, "spatial adaptive inherits perceptual strength"),
        (resolve_perceptual_strength(False, True, True, 3, 1.5) == 1.0, "hybrid strength is clamped"),
        (resolve_perceptual_strength(False, True, True, 0, 0.8) == 0.0, "Fixed Quality ignores perceptual strength"),
        (resolve_perceptual_strength(False, True, True, 2, 0.8) == 0.0, "Frame-Time Guard ignores perceptual salience"),
        (resolve_perceptual_strength(True, True, True, 1, 0.8) == 0.0, "local override ignores Framework strength"),
        (resolve_perceptual_strength(False, False, True, 1, 0.8) == 0.0, "Framework-off fallback disables the feature"),
        (perceptual_complexity(0.42, 0.5, 0.8) == 0.42, "midpoint salience is neutral"),
        (perceptual_complexity(0.42, 0.0, 0.0) == 0.42, "zero strength is an exact passthrough"),
        (perceptual_complexity(0.42, 1.0, 1.0) > 0.42, "high salience increases spatial budget"),
        (perceptual_complexity(0.42, 0.0, 1.0) < 0.42, "low salience decreases spatial budget"),
        (perceptual_complexity(0.42, 1.0, 2.0) <= 1.0, "complexity remains bounded"),
    ]
    failures = [label for passed, label in tests if not passed]
    for passed, label in tests:
        print(f"  {'PASS' if passed else 'FAIL'} {label}")
    print(f"adaptive sampling self-test: {len(tests) - len(failures)}/{len(tests)} passed")
    return 1 if failures else 0


def audit(root: Path) -> int:
    errors: list[str] = []

    def require(condition: bool, message: str) -> None:
        if not condition:
            errors.append(message)

    framework = (root / "Shaders/EchelonFX/Core/EchelonFX_Framework.fx").read_text(encoding="utf-8")
    adaptive_sampling = (root / "Shaders/EchelonFX/Core/EchelonFX_AdaptiveSampling.fxh").read_text(encoding="utf-8")

    kernel = (root / "Shaders/EchelonFX/Core/EchelonFX_Kernel.fxh").read_text(encoding="utf-8")
    require(
        "Width = (BUFFER_WIDTH + 1) / 2;" in adaptive_sampling
        and "Height = (BUFFER_HEIGHT + 1) / 2;" in adaptive_sampling
        and "Format = RGBA16F;" in adaptive_sampling
        and "EFX_PerceptualBudgetSample(float2 uv)" in adaptive_sampling
        and "float result = complexity;" in adaptive_sampling
        and "if (strength > 0.0)" in adaptive_sampling
        and "return result;" in adaptive_sampling,
        "shared salience target must be half-resolution R16F and strength zero must bypass its complexity bias",
    )
    require(
        "Width = 16; Height = 1; Format = RGBA16F;" in kernel
        and "float x = (float(index) + 0.5) / 16.0;" in kernel,
        "Framework controls must append texel 15 without altering existing texel addressing",
    )
    require(
        'ui_label = "Perceptual Budget Strength"' in framework
        and "> = 0.0;" in framework
        and "EFX_Framework_PerceptualBudgetStrength, 0.0, 0.0, 0.0" in framework
        and "float4 EFX_Framework_PerceptualBudgetPixel(float2 uv : TEXCOORD)" in framework
        and "return float4(0.5, 0.0, 0.0, 0.0);" in framework
        and "return float4(max(colorSalience, depthSalience), 0.0, 0.0, 0.0);" in framework
        and "pass PerceptualSampleBudget" in framework
        and "RenderTarget = EFX_PerceptualBudgetMap;" in framework
        and "const float depthAvailable = EFX_Kernel_Texel(1).y;" in framework
        and "if (depthAvailable > 0.5)" in framework
        and "depthSalience = saturate(depthRange / max(centerDepth, 0.05) * 4.0);" in framework,
        "Framework must publish zero-default strength, build salience, and guard depth taps with the published depth-presence texel",
    )
    require(
        "state.perceptualBudgetStrength" in adaptive_sampling
        and "!overrideAdaptive && frameworkActive" in adaptive_sampling
        and "(state.policy == 1 || state.policy == 3)" in adaptive_sampling,
        "resolver must restrict perceptual budgeting to inherited spatial/hybrid policies",
    )

    require(
        "clamp(localSkipLowDepthWeightThreshold, 0.0, 0.25)" in adaptive_sampling
        and "clamp(texel9.z, 0.0, 0.25)" in adaptive_sampling
        and "state.skipLowDepthWeightColor = state.skipLowDepthWeightThreshold > 0.0;" in adaptive_sampling
        and "texel9.z > 0.5" not in adaptive_sampling,
        "shared resolver must preserve the published 0-0.25 threshold rather than treating it as a Boolean",
    )
    require(
        "ui_max = 0.25" in framework
        and "EFX_Framework_SkipLowDepthWeightColor" in framework
        and "outColor = float4(EFX_Framework_CASpread, EFX_Framework_MinimumBudgetRatio, EFX_Framework_SkipLowDepthWeightColor," in framework,
        "framework must publish the continuous Skip Low Depth-Weight Color threshold in control texel 9.z",
    )
    fixed_quality_fast_path = (
        "if (policy == 0) return requested;" in adaptive_sampling
        or (
            "int resolvedCount = requested;" in adaptive_sampling
            and "if (policy != 0)" in adaptive_sampling
            and "return resolvedCount;" in adaptive_sampling
        )
    )
    budget_floor_policy_gate = (
        "if (policy == 2 || policy == 3)" in adaptive_sampling
        and "float floorRatio = clamp(minimumBudgetRatio, 0.25, 1.0);" in adaptive_sampling
        and adaptive_sampling.find("if (policy == 2 || policy == 3)")
            < adaptive_sampling.find("float floorRatio = clamp(minimumBudgetRatio, 0.25, 1.0);")
    )
    require(
        fixed_quality_fast_path and budget_floor_policy_gate,
        "the shared budget helper must keep the zero-work Fixed Quality path and consume the floor only for policies 2/3",
    )

    for effect, (override_name, kind) in CONSUMERS.items():
        category = "Lighting" if effect in ("AmbientOcclusion", "GlobalIllumination", "Reflections", "VirtualLights") else "Cinematic"
        path = root / f"Shaders/EchelonFX/{category}/EchelonFX_{effect}.fx"
        if not path.is_file():
            errors.append(f"{effect}: source file is missing")
            continue
        source = path.read_text(encoding="utf-8")
        source_flat = " ".join(source.split())
        direct_policy_texel = "float4 EFX_FW6AS = EFX_Kernel_Texel(6);" in source
        lazy_policy_texel = (
            effect in ("VolumetricDust", "VolumetricFog")
            and f"const bool asControlsNeeded = !{override_name} && EFX_FWActive;" in source
            and "float4 EFX_FW6AS = asControlsNeeded ? EFX_Kernel_Texel(6) : float4(0.0, 0.0, 0.0, 0.0);" in source
        )
        cached_policy_texel = (
            effect == "VirtualLights"
            and f"float4 EFX_FW6AS = (!{override_name} && EFX_FWActive)" in source
            and "? EFX_Kernel_Texel(6) : 0.0.xxxx;" in source
        )
        explicit_branch_policy_texel = (
            effect == "GlobalIllumination"
            and "float4 EFX_FW6AS = 0.0.xxxx;" in source
            and f"[branch] if (!{override_name} && EFX_FWActive)" in source_flat
            and "EFX_FW6AS = EFX_Kernel_Texel(6);" in source
        )
        require(
            "EFX_Kernel_AdaptiveSamplingState(" in source
            and (direct_policy_texel or lazy_policy_texel or cached_policy_texel or explicit_branch_policy_texel),
            f"{effect}: shared adaptive state and Framework policy texel must remain wired (directly or through the local-override guard)",
        )

        require(
            "EFX_FW9AS, EFX_FW15AS)" in source_flat
            and "EFX_PerceptualBudgetComplexity(" in source
            and "EFX_PerceptualBudgetSample(uv)" in source
            and "EFX_Kernel_Texel(15)" in source
            and f"!{override_name} && EFX_FWActive && EFX_FW6AS.y > 0.5" in source_flat
            and "(EFX_FW6AS.z == 1.0 || EFX_FW6AS.z == 3.0)" in source_flat
            and source.count("EFX_PerceptualBudgetSample(uv)") == 1
            and source.count("EFX_Kernel_Texel(15)") == 1,
            f"{effect}: exactly one guarded salience read must feed its inherited spatial/hybrid budget paths",
        )

        # The salience texture is a single extra read, so keep it behind
        # each consumer's actual work gate. This preserves the exact default
        # budget while avoiding a fetch on neutral, rejected or RT-idle pixels.
        sample_call = "perceptualSalience = EFX_PerceptualBudgetSample(uv);"
        sample_index = source.find(sample_call)
        if effect == "AmbientOcclusion":
            active_index = source.find("if (aoActive && region > 0.0)")
            require(active_index >= 0 and sample_index > active_index,
                    f"{effect}: salience must be sampled only inside the contribution/depth-region gate")
        elif effect == "GlobalIllumination":
            active_index = source.find("if (giActive)")
            require(active_index >= 0 and sample_index > active_index,
                    f"{effect}: salience must be sampled only inside the active receiver gate")
        elif effect == "Reflections":
            active_index = source.find("if (ssrActive)")
            surface_gate_index = source.find("if (targetGate <= 0.0)")
            require(active_index >= 0 and surface_gate_index >= 0
                    and sample_index > surface_gate_index,
                    f"{effect}: salience must be sampled only after the active receiver and surface-target gates")
        elif effect == "VolumetricFog":
            active_index = source.find("const bool fogPerceptualBudgetPath =")
            require(active_index >= 0 and sample_index > active_index
                    and "fogDepth > fogStart" in source[active_index:sample_index]
                    and "fogHeightMask > EFX_EPSILON" in source[active_index:sample_index],
                    f"{effect}: salience must be fetched only for an active scattered or RT path inside the fog depth/height span")
        elif effect == "VolumetricDust":
            active_index = source.find("if (rtState.enabled && rtState.rayLength > 0.0 && dustAmount > 0.0")
            require(active_index >= 0 and sample_index > active_index,
                    f"{effect}: salience must be sampled only inside the non-empty path-traced lighting gate")

        if effect == "VirtualLights" and kind == "budget":
            require(
                "const float4 EFX_FW9AS = needsFrameworkAdaptiveBudget ? fw9 : 0.0.xxxx;" in source,
                f"{effect}: cached Framework budget data must become a neutral payload when the global budget is unused",
            )
            require(
                "const bool screenshotStateNeeded = debugMode >= 2 && EFX_FWActive;" in source
                and "float4 fw9 = screenshotStateNeeded ? EFX_Kernel_Texel(9) : float4(1.0, 0.0, 0.5, 0.0);" in source_flat
                and "const bool needsFrameworkAdaptiveBudget = !EFX_VL_OverrideAS" in source_flat
                and "&& EFX_FWActive && EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0;" in source_flat
                and "if (needsFrameworkAdaptiveBudget && !screenshotStateNeeded)" in source_flat
                and "fw9 = EFX_Kernel_Texel(9);" in source
                and source.count("EFX_Kernel_Texel(9)") == 2,
                f"{effect}: screenshot and adaptive budget consumers must share one cached texel-9 read with a guarded fallback fetch",
            )
        else:
            require(
                "float4 EFX_FW9AS = 0.0.xxxx;" in source
                and source.count("EFX_FW9AS = EFX_Kernel_Texel(9);") == 1,
                f"{effect}: adaptive-budget channel must default to neutral and have exactly one guarded assignment",
            )
            if kind == "budget":
                condition = (
                    f"if (!{override_name} && EFX_FWActive && "
                    "EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0)"
                )
            else:
                condition = f"if (!{override_name} && EFX_FWActive)"
            call = "EFX_FW9AS = EFX_Kernel_Texel(9);"
            require(
                condition in source and call in source and source.index(condition) < source.index(call),
                f"{effect}: texel 9 read must be inside its exact uniform-coherent use guard",
            )
            require(
                source.count(call) == 1,
                f"{effect}: unexpected unguarded or duplicate texel 9 read",
            )

    if errors:
        for error in errors:
            print(f"FAIL: {error}")
        print(f"adaptive sampling contract audit: FAILED ({len(errors)} finding(s))")
        return 1

    print(
        "adaptive sampling contract audit: PASS "
        f"({len(CONSUMERS)} consumers; shared threshold/floor; "
        "zero-default half-resolution salience map; guarded policy inheritance)"
    )
    return 0


def main() -> int:
    args = sys.argv[1:]
    root = Path(__file__).resolve().parents[2]
    if args == ["--self-test"]:
        return self_test()
    if args:
        print("usage: audit-adaptive-sampling-contract.py [--self-test]", file=sys.stderr)
        return 2
    return audit(root)


if __name__ == "__main__":
    raise SystemExit(main())
