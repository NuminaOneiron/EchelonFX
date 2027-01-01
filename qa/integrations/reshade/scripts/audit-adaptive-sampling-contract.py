#!/usr/bin/env python3
"""Audit shared adaptive-sampling controls and Framework control-texture layout."""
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
    """Mirror local/global threshold selection in the shader resolver."""
    return clamp(local if override or not framework_active else shared, 0.0, 0.25)


def needs_budget_texel(override: bool, framework_active: bool, adaptive_enabled: bool, policy: int) -> bool:
    """Only inherited policies 2/3 consume the shared minimum-budget channel."""
    return not override and framework_active and adaptive_enabled and policy >= 2


def self_test() -> int:
    tests = [
        (resolve_threshold(False, 0.02, True, 0.00) == 0.00, "global zero threshold disables rejection"),
        (resolve_threshold(False, 0.02, True, 0.02) == 0.02, "global default threshold is preserved"),
        (resolve_threshold(False, 0.02, True, 0.25) == 0.25, "global maximum threshold is preserved"),
        (resolve_threshold(False, 0.02, True, 1.00) == 0.25, "out-of-range threshold is clamped"),
        (resolve_threshold(False, 0.02, True, -1.00) == 0.00, "negative threshold is clamped"),
        (resolve_threshold(True, 0.07, True, 0.02) == 0.07, "local override wins"),
        (resolve_threshold(False, 0.07, False, 0.02) == 0.07, "framework-off fallback uses local threshold"),
        (not needs_budget_texel(False, True, False, 3), "adaptive-off skips global budget texel"),
        (not needs_budget_texel(False, True, True, 0), "Fixed Quality skips budget floor"),
        (not needs_budget_texel(False, True, True, 1), "Depth/Edge Adaptive skips budget floor"),
        (needs_budget_texel(False, True, True, 2), "Frame-Time Guard reads budget floor"),
        (needs_budget_texel(False, True, True, 3), "Hybrid Adaptive reads budget floor"),
        (not needs_budget_texel(True, True, True, 3), "local override skips global budget texel"),
        (not needs_budget_texel(False, False, True, 3), "framework-off skips global budget texel"),
    ]
    failures = [label for passed, label in tests if not passed]
    for passed, label in tests:
        print(f"  {'PASS' if passed else 'FAIL'} {label}")
    print(f"adaptive sampling self-test: {len(tests) - len(failures)}/{len(tests)} passed")
    return 1 if failures else 0


def audit(root: Path) -> int:
    errors: list[str] = []

    def require(ok: bool, message: str) -> None:
        if not ok:
            errors.append(message)

    framework = (root / "Shaders/EchelonFX/Core/EchelonFX_Framework.fx").read_text(encoding="utf-8")
    adaptive = (root / "Shaders/EchelonFX/Core/EchelonFX_AdaptiveSampling.fxh").read_text(encoding="utf-8")
    kernel = (root / "Shaders/EchelonFX/Core/EchelonFX_Kernel.fxh").read_text(encoding="utf-8")

    require("Width = 15; Height = 1; Format = RGBA16F;" in kernel
            and "float x = (float(index) + 0.5) / 15.0;" in kernel,
            "Framework controls must use 15 texels and matching texel-center addressing")
    require("EFX_Framework_PerceptualBudgetStrength" not in framework
            and "EFX_Framework_PerceptualBudgetPixel" not in framework
            and "pass PerceptualSampleBudget" not in framework
            and "EFX_PerceptualBudgetMap" not in adaptive
            and "EFX_PerceptualBudgetSample" not in adaptive
            and "EFX_PerceptualBudgetComplexity" not in adaptive
            and "perceptualBudgetStrength" not in adaptive,
            "perceptual sample-budgeting feature must be absent from Framework and shared module")
    require("Texel 15" not in kernel and "indices 0-15" not in kernel and "16x1" not in kernel,
            "Framework control documentation must describe only indices 0-14")
    require("clamp(localSkipLowDepthWeightThreshold, 0.0, 0.25)" in adaptive
            and "clamp(texel9.z, 0.0, 0.25)" in adaptive
            and "state.skipLowDepthWeightColor = state.skipLowDepthWeightThreshold > 0.0;" in adaptive
            and "texel9.z > 0.5" not in adaptive,
            "shared resolver must preserve the continuous 0-0.25 threshold")
    require("ui_max = 0.25" in framework
            and "EFX_Framework_SkipLowDepthWeightColor" in framework
            and "outColor = float4(EFX_Framework_CASpread, EFX_Framework_MinimumBudgetRatio, EFX_Framework_SkipLowDepthWeightColor," in framework,
            "Framework must publish Skip Low Depth-Weight Color in texel 9.z")

    fixed_fast_path = ("if (policy == 0) return requested;" in adaptive or
                       ("int resolvedCount = requested;" in adaptive and
                        "if (policy != 0)" in adaptive and "return resolvedCount;" in adaptive))
    floor_gate = ("if (policy == 2 || policy == 3)" in adaptive and
                  "float floorRatio = clamp(minimumBudgetRatio, 0.25, 1.0);" in adaptive and
                  adaptive.find("if (policy == 2 || policy == 3)") <
                  adaptive.find("float floorRatio = clamp(minimumBudgetRatio, 0.25, 1.0);"))
    require(fixed_fast_path and floor_gate, "Fixed Quality fast path and policy-2/3 floor gate must remain")

    for effect, (override, kind) in CONSUMERS.items():
        category = "Lighting" if effect in ("AmbientOcclusion", "GlobalIllumination", "Reflections", "VirtualLights") else "Cinematic"
        path = root / f"Shaders/EchelonFX/{category}/EchelonFX_{effect}.fx"
        if not path.is_file():
            errors.append(f"{effect}: source missing")
            continue
        source = path.read_text(encoding="utf-8")
        flat = " ".join(source.split())
        direct = "float4 EFX_FW6AS = EFX_Kernel_Texel(6);" in source
        lazy = (effect in ("VolumetricDust", "VolumetricFog") and
                f"const bool asControlsNeeded = !{override} && EFX_FWActive;" in source and
                "float4 EFX_FW6AS = asControlsNeeded ? EFX_Kernel_Texel(6) : float4(0.0, 0.0, 0.0, 0.0);" in source)
        cached = (effect == "VirtualLights" and
                  f"float4 EFX_FW6AS = (!{override} && EFX_FWActive)" in source and
                  "? EFX_Kernel_Texel(6) : 0.0.xxxx;" in source)
        branched = (effect == "GlobalIllumination" and "float4 EFX_FW6AS = 0.0.xxxx;" in source and
                    f"[branch] if (!{override} && EFX_FWActive)" in flat and
                    "EFX_FW6AS = EFX_Kernel_Texel(6);" in source)
        # Ambient Occlusion guards the texel-6 read behind the same uniform branch
        # (the local-override and framework-off routes skip the fetch).
        ao_gated = (effect == "AmbientOcclusion" and
                    "float4 EFX_FW6AS = 0.0.xxxx;" in source and
                    f"[branch] if (!{override} && EFX_FWActive)" in flat and
                    "EFX_FW6AS = EFX_Kernel_Texel(6);" in source)
        # Reflections adopted the sibling GI/AO lazy form (Task 1's texel-fetch
        # gating): same zero-initialized texel 6 behind the uniform branch.
        ssr_gated = (effect == "Reflections" and
                     "float4 EFX_FW6AS = 0.0.xxxx;" in source and
                     f"[branch] if (!{override} && EFX_FWActive)" in flat and
                     "EFX_FW6AS = EFX_Kernel_Texel(6);" in source)
        require("EFX_Kernel_AdaptiveSamplingState(" in source and "EFX_FW9AS)" in flat and
                (direct or lazy or cached or branched or ao_gated or ssr_gated),
                f"{effect}: shared adaptive resolver must remain wired")
        require(not any(t in source for t in ("EFX_PerceptualBudget", "perceptualSalience",
                                              "perceptualBudgetStrength", "EFX_FW15AS", "Texel(15)")),
                f"{effect}: deleted salience integration must not remain")

        if effect == "VirtualLights":
            require("const float4 EFX_FW9AS = needsFrameworkAdaptiveBudget ? fw9 : 0.0.xxxx;" in source and
                    "const bool needsFrameworkAdaptiveBudget = !EFX_VL_OverrideAS" in flat and
                    "&& EFX_FWActive && EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0;" in flat and
                    "if (needsFrameworkAdaptiveBudget && !screenshotStateNeeded)" in flat and
                    source.count("EFX_Kernel_Texel(9)") == 2,
                    "VirtualLights: screenshot and adaptive policies must share guarded texel-9 reads")
        else:
            call = "EFX_FW9AS = EFX_Kernel_Texel(9);"
            condition = (f"if (!{override} && EFX_FWActive && EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0)"
                         if kind == "budget" else f"if (!{override} && EFX_FWActive)")
            require("float4 EFX_FW9AS = 0.0.xxxx;" in source and source.count(call) == 1 and
                    condition in source and source.index(condition) < source.index(call),
                    f"{effect}: texel-9 read must remain guarded by its effective policy")

    if errors:
        for error in errors:
            print(f"FAIL: {error}")
        print(f"adaptive sampling contract audit: FAILED ({len(errors)} finding(s))")
        return 1
    print(f"adaptive sampling contract audit: PASS ({len(CONSUMERS)} consumers; "
          "shared threshold/floor; 15-texel Framework controls; no salience resource)")
    return 0


def main() -> int:
    args = sys.argv[1:]
    root = Path(__file__).resolve().parents[4]
    if args == ["--self-test"]:
        return self_test()
    if args:
        print("usage: audit-adaptive-sampling-contract.py [--self-test]", file=sys.stderr)
        return 2
    return audit(root)


if __name__ == "__main__":
    raise SystemExit(main())
