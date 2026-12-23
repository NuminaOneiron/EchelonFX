#!/usr/bin/env python3
"""Deterministic EchelonFX declared-texture resource budget estimator.

This checks declared logical texture footprints from resource-policy.json. It is
not a GPU profiler, a runtime allocation query, or a hard VRAM quota enforcer.
All declared textures are counted conservatively; pooling savings and driver
alignment/overhead are not credited. Standard library only.
"""
from __future__ import annotations
import argparse
import json
import math
import sys

# cp1252 Windows consoles cannot encode the em/en dashes this tool prints;
# keep stdout UTF-8-capable (best-effort; a hardened console is not an error).
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_POLICY = ROOT / "Shaders" / "EchelonFX" / "resource-policy.json"
MIB = 1024 * 1024

class PolicyError(ValueError):
    pass

def _positive_number(value: Any, label: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value <= 0:
        raise PolicyError(f"{label} must be a finite positive number")
    return float(value)

def _positive_integer(value: Any, label: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
        raise PolicyError(f"{label} must be a positive integer")
    return value

def _load_policy(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise PolicyError(f"could not read policy {path}: {exc}") from exc
    if not isinstance(data, dict) or data.get("schemaVersion") != 1:
        raise PolicyError("unsupported or missing schemaVersion (expected 1)")
    if not isinstance(data.get("effects"), list) or not data["effects"]:
        raise PolicyError("effects must be a non-empty array")
    return data

def _effect_budget(effect: dict[str, Any], width: int, height: int, overrides: dict[str, float]) -> float:
    if effect["id"] in overrides:
        value = overrides[effect["id"]]
    else:
        per_resolution = effect.get("budgetMiBByResolution", {})
        if not isinstance(per_resolution, dict):
            raise PolicyError(f"{effect['id']}: budgetMiBByResolution must be an object")
        exact = per_resolution.get(f"{width}x{height}")
        value = exact if exact is not None else effect.get("defaultBudgetMiB", 0)
    return _positive_number(value, f"{effect['id']} budget MiB")

def estimate_effect(effect: dict[str, Any], formats: dict[str, int], width: int, height: int) -> dict[str, Any]:
    _positive_integer(width, "output width")
    _positive_integer(height, "output height")
    records = []
    declared_bytes = 0
    texture_specs = list(effect.get("textures", [])) + list(effect.get("assets", []))
    for texture in texture_specs:
        name = texture.get("name")
        fmt = texture.get("format")
        if not isinstance(name, str) or not name:
            raise PolicyError(f"{effect.get('id')}: texture name is missing")
        if fmt not in formats:
            raise PolicyError(f"{effect.get('id')}/{name}: unsupported format {fmt!r}")
        dimension_type = texture.get("dimensionType", "scaled2d")
        if dimension_type in ("fixed2d", "fixed3d"):
            w = _positive_integer(texture.get("width"), f"{effect['id']}/{name}.width")
            h = _positive_integer(texture.get("height"), f"{effect['id']}/{name}.height")
            if dimension_type == "fixed3d":
                depth = _positive_integer(texture.get("depth"), f"{effect['id']}/{name}.depth")
                resource_type = "3d-asset"
            else:
                depth = 1
                resource_type = "2d-asset"
                if "depth" in texture and texture["depth"] not in (1, None):
                    raise PolicyError(f"{effect['id']}/{name}.depth must be 1 for fixed2d resources")
        elif dimension_type == "scaled2d":
            sx = _positive_number(texture.get("widthScale"), f"{effect['id']}/{name}.widthScale")
            sy = _positive_number(texture.get("heightScale"), f"{effect['id']}/{name}.heightScale")
            w = max(1, int(math.ceil(width * sx)))
            h = max(1, int(math.ceil(height * sy)))
            depth = 1
            resource_type = "2d-intermediate"
        else:
            raise PolicyError(f"{effect['id']}/{name}: unsupported dimensionType {dimension_type!r}")
        bytes_per_pixel = int(formats[fmt])
        base_bytes = w * h * depth * bytes_per_pixel
        # Prefer explicit mipLevels when the exact chain length is known.
        # Sum each level's integer dimensions rather than multiplying by 4/3:
        # truncated chains and odd-sized render targets do not have a constant
        # geometric factor at every resolution. Keep mipChainFactor as a
        # compatibility path for existing manifests that only have an estimate.
        mip_levels = _positive_integer(texture.get("mipLevels", 1), f"{effect['id']}/{name}.mipLevels")
        if "mipLevels" in texture and "mipChainFactor" in texture:
            raise PolicyError(f"{effect['id']}/{name}: declare mipLevels or mipChainFactor, not both")
        if mip_levels > 1:
            size = sum(max(1, w // (2 ** level)) * max(1, h // (2 ** level))
                       * max(1, depth // (2 ** level)) * bytes_per_pixel
                       for level in range(mip_levels))
            mip_factor = size / base_bytes
        else:
            size = base_bytes
            mip_factor = 1.0
            if "mipChainFactor" in texture:
                mip_factor = _positive_number(texture["mipChainFactor"], f"{effect['id']}/{name}.mipChainFactor")
                if mip_factor < 1.0:
                    raise PolicyError(f"{effect['id']}/{name}: mipChainFactor must be >= 1.0")
                size = int(round(size * mip_factor))
        declared_bytes += size
        records.append({"name": name, "type": resource_type, "format": fmt, "width": w, "height": h, "depth": depth, "bytesPerPixel": bytes_per_pixel, "bytes": size,
                        "mipLevels": mip_levels, "mipChainFactor": mip_factor,
                        "MiB": round(size / MIB, 4), "pooledEligible": bool(texture.get("pooled", False)),
                        "source": texture.get("source"), "lifetimePasses": [texture.get("firstPass"), texture.get("lastPass")]})
    # Optional lower bound: determine peak live bytes by pass. Last/first-pass
    # intervals are inclusive because an input and output coexist during a pass.
    peak_live = 0
    if records:
        max_pass = max((t.get("lastPass") or 0) for t in texture_specs)
        for pass_index in range(max_pass + 1):
            live = 0
            for texture, record in zip(texture_specs, records):
                first = texture.get("firstPass")
                last = texture.get("lastPass")
                if first is None or last is None or first <= pass_index <= last:
                    live += record["bytes"]
            peak_live = max(peak_live, live)
    return {"id": effect.get("id"), "file": effect.get("file"), "textureCount": len(records),
            "textures": records, "declaredBytes": declared_bytes, "declaredMiB": round(declared_bytes / MIB, 4),
            "estimatedPeakLiveBytes": peak_live, "estimatedPeakLiveMiB": round(peak_live / MIB, 4),
            "budgetMiB": None, "withinBudget": None}

def build_report(policy: dict[str, Any], width: int, height: int, overrides: dict[str, float]) -> dict[str, Any]:
    _positive_integer(width, "output width")
    _positive_integer(height, "output height")
    accounting = policy.get("accounting", {})
    formats = accounting.get("formatsBytesPerPixel", {})
    if not isinstance(formats, dict) or not formats:
        raise PolicyError("accounting.formatsBytesPerPixel must be a non-empty object")
    for format_name, byte_count in formats.items():
        if not isinstance(format_name, str) or not format_name or isinstance(byte_count, bool) or not isinstance(byte_count, int) or byte_count <= 0:
            raise PolicyError(f"format {format_name!r} must have a positive integer bytes-per-pixel value")
    effects = []
    seen = set()
    for effect in policy["effects"]:
        if not isinstance(effect, dict) or not isinstance(effect.get("id"), str):
            raise PolicyError("every effect must be an object with a string id")
        if effect["id"] in seen:
            raise PolicyError(f"duplicate effect id {effect['id']}")
        seen.add(effect["id"])
        for collection_name in ("textures", "assets"):
            collection = effect.get(collection_name, [])
            if not isinstance(collection, list) or any(not isinstance(item, dict) for item in collection):
                raise PolicyError(f"{effect['id']}: {collection_name} must be a list of texture objects")
        estimate = estimate_effect(effect, formats, width, height)
        budget = _effect_budget(effect, width, height, overrides)
        if budget <= 0 or not math.isfinite(budget):
            raise PolicyError(f"{effect['id']}: budget must be finite and positive")
        estimate["budgetMiB"] = round(budget, 4)
        estimate["withinBudget"] = estimate["declaredMiB"] <= budget + 1e-7
        estimate["excessMiB"] = round(max(0.0, estimate["declaredMiB"] - budget), 4)
        effects.append(estimate)
    unknown_overrides = set(overrides) - seen
    if unknown_overrides:
        raise PolicyError("unknown budget override effect ID(s): " + ", ".join(sorted(unknown_overrides)))
    return {"schemaVersion": 1, "group": policy.get("group", "EchelonFX"), "resolution": {"width": width, "height": height},
            "budgetMetric": accounting.get("budgetMetric", "declared-footprint"),
            "policyNotes": ["All declared intermediate textures are counted; no pooling savings are credited.",
                            "Backbuffer/depth inputs, driver alignment, hidden runtime allocations, and allocator overhead are excluded.",
                            "This estimate cannot enforce an exact GPU-memory quota through ordinary ReShade FX."],
            "effects": effects, "totals": {"declaredBytes": sum(e["declaredBytes"] for e in effects),
            "declaredMiB": round(sum(e["declaredBytes"] for e in effects) / MIB, 4),
            "allWithinBudget": all(e["withinBudget"] for e in effects)}}

def _self_test() -> int:
    checks = 0
    def check(condition: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not condition:
            raise AssertionError(f"self-test {checks} failed: {message}")
    fmt = {"RGBA16F": 8, "R8": 1}
    one = {"id": "T", "file": "x.fx", "textures": [{"name": "t", "widthScale": 0.5, "heightScale": 0.5, "format": "RGBA16F", "pooled": True, "firstPass": 0, "lastPass": 1}]}
    e = estimate_effect(one, fmt, 1920, 1080)
    check(e["textures"][0]["width"] == 960, "half-resolution width")
    check(e["textures"][0]["height"] == 540, "half-resolution height")
    odd = estimate_effect(one, fmt, 1, 1)
    check(odd["textures"][0]["width"] == 1 and odd["textures"][0]["height"] == 1, "minimum resource dimensions at 1x1")
    odd_three = estimate_effect(one, fmt, 3, 3)
    check(odd_three["textures"][0]["width"] == 2 and odd_three["textures"][0]["height"] == 2, "ceil-half dimensions match texture declarations for odd buffers")
    check(e["declaredBytes"] == 960 * 540 * 8, "byte-size arithmetic")
    check(e["textures"][0]["pooledEligible"] is True, "pooling metadata")
    check(e["estimatedPeakLiveBytes"] == e["declaredBytes"], "single texture lifetime")
    check(estimate_effect({"id": "E", "textures": []}, fmt, 1920, 1080)["declaredBytes"] == 0, "zero-resource effect")
    fixed = estimate_effect({"id": "L", "textures": [], "assets": [{"name": "lut", "dimensionType": "fixed3d", "width": 17, "height": 17, "depth": 17, "format": "RGBA16F"}]}, fmt, 1920, 1080)
    check(fixed["declaredBytes"] == 17 * 17 * 17 * 8, "fixed 3D LUT footprint")
    fixed2d = estimate_effect({"id": "A", "textures": [], "assets": [{"name": "atlas", "dimensionType": "fixed2d", "width": 1024, "height": 512, "depth": 1, "format": "RGBA8"}]}, {**fmt, "RGBA8": 4}, 1920, 1080)
    check(fixed2d["textures"][0]["type"] == "2d-asset" and fixed2d["declaredBytes"] == 1024 * 512 * 4, "fixed 2D atlas footprint")
    try:
        estimate_effect({"id": "bad", "textures": [], "assets": [{"name": "atlas", "dimensionType": "wrong", "width": 1, "height": 1, "format": "R8"}]}, fmt, 1, 1)
        check(False, "reject unknown dimension type")
    except PolicyError:
        check(True, "reject unknown dimension type")
    try:
        estimate_effect({"id": "bad", "textures": [{"name": "x", "widthScale": 1, "heightScale": 1, "format": "MISSING"}]}, fmt, 1, 1)
        check(False, "reject unknown pixel format")
    except PolicyError:
        check(True, "reject unknown pixel format")
    try:
        estimate_effect({"id": "bad", "textures": [{"name": "x", "widthScale": 0, "heightScale": 1, "format": "R8"}]}, fmt, 1, 1)
        check(False, "reject zero scale")
    except PolicyError:
        check(True, "reject zero scale")
    try:
        estimate_effect({"id": "bad", "textures": [], "assets": [{"name": "bad", "dimensionType": "fixed2d", "width": 1.5, "height": 2, "format": "R8"}]}, fmt, 1, 1)
        check(False, "reject fractional static texture dimension")
    except PolicyError:
        check(True, "reject fractional static texture dimension")
    try:
        build_report({"schemaVersion": 1, "effects": [{"id": "X", "textures": [], "defaultBudgetMiB": 1}, {"id": "X", "textures": [], "defaultBudgetMiB": 1}]}, 1, 1, {})
        check(False, "reject duplicate effects")
    except PolicyError:
        check(True, "reject duplicate effects")
    p = _load_policy(DEFAULT_POLICY)
    catalog_path = ROOT / "Shaders" / "EchelonFX" / "effect-catalog.json"
    try:
        catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise PolicyError(f"cannot load EchelonFX effect catalog for self-test: {exc}") from exc
    expected_effect_count = len(catalog.get("effects", []))
    check(len(p["effects"]) == expected_effect_count, f"resource manifest covers all {expected_effect_count} catalogued effects")
    report = build_report(p, 1920, 1080, {})
    check(report["totals"]["allWithinBudget"], "default 1080p budgets fit")
    bloom = next(x for x in report["effects"] if x["id"] == "EchelonFX_Bloom")
    bloom_policy = next(x for x in p["effects"] if x["id"] == "EchelonFX_Bloom")
    bloom_scratch = len(bloom_policy.get("textures", []))
    bloom_assets = bloom_policy.get("assets", [])
    bloom_asset_bytes = sum(a["width"] * a["height"] * p["accounting"]["formatsBytesPerPixel"][a["format"]] for a in bloom_assets)
    # Post-split pinned values (Task 13): the former EchelonFX_BloomDiffusion
    # effect split into EchelonFX_Bloom + EchelonFX_Diffusion. Bloom keeps the
    # four pooled half-resolution RGBA16F scratch buffers (Extract, Horizontal,
    # Blur, Scale3) plus the fifth texture, the unpooled persistent
    # EFX_Bloom_HistoryTex (the same ceil-half RGBA16F footprint; pooled=false
    # is a correctness requirement for cross-frame temporal state and is pinned
    # by the source-contract validator and the policy rationale); the diffusion
    # source buffer moved to EchelonFX_Diffusion as EFX_Diffusion_SourceTex.
    # The lens-dirt catalog textures live in EchelonFX_AdaptiveLens and the
    # generated LUT panels are declared by the ColorTone-generated catalog
    # include (not re-enumerated per effect).
    check(bloom_scratch == 4, "post-split Bloom declares exactly 4 pooled scratch textures (the unpooled persistent history was removed when the temporal persistence stage was eliminated; the diffusion source buffer moved to EchelonFX_Diffusion)")
    check(len(bloom_assets) == 0 and bloom_asset_bytes == 0, "post-split Bloom asset catalog is empty and its asset byte total is zero (lens-dirt catalog in EchelonFX_AdaptiveLens, LUT panels in the generated ColorTone include)")
    check(bloom["textureCount"] == bloom_scratch + len(bloom_assets)
          and bloom["declaredBytes"] == bloom_scratch * 960 * 540 * 8 + bloom_asset_bytes,
          "bloom accounting covers every scratch texture plus assets with the conservative per-buffer footprint")
    check(bloom["declaredBytes"] == 4 * 960 * 540 * 8, "post-split Bloom 1080p declared footprint is 4 ceil-half RGBA16F pooled scratch buffers = 16588800 bytes")
    diffusion = next(x for x in report["effects"] if x["id"] == "EchelonFX_Diffusion")
    diffusion_policy = next(x for x in p["effects"] if x["id"] == "EchelonFX_Diffusion")
    check(len(diffusion_policy.get("textures", [])) == 1 and not diffusion_policy.get("assets")
          and diffusion["declaredBytes"] == 960 * 540 * 8
          and diffusion_policy["textures"][0]["name"] == "EFX_Diffusion_SourceTex",
          "post-split Diffusion carries exactly the renamed EFX_Diffusion_SourceTex scratch buffer = 4147200 bytes at 1080p")
    hdr = next(x for x in report["effects"] if x["id"] == "EchelonFX_HDR")
    hdr_manifest = next(x for x in p["effects"] if x["id"] == "EchelonFX_HDR")
    atlas_format_sizes = p.get("accounting", {}).get("formatsBytesPerPixel", {})
    # HDR resource set (unchanged by the split): the two pooled 32x32
    # normalization grids, seven persistent 1x1 RGBA16F state textures (the
    # exposure trio plus the four normalization adapted/history pairs) and the
    # pooled half-resolution guided-analysis buffer (scaled2d, ceil-half of
    # the reference resolution). The generated LUT catalog assets moved with
    # the LUT stage to EchelonFX_ColorTone's generated include.
    hdr_1x1_count = sum(1 for t in hdr_manifest.get("textures", []) if t.get("width") == 1 and t.get("height") == 1)
    hdr_grid_bytes = sum(t["width"] * t["height"] * atlas_format_sizes[t["format"]]
                         for t in hdr_manifest.get("textures", []) if "width" in t and not (t.get("width") == 1 and t.get("height") == 1))
    hdr_scaled_bytes = sum(((1920 + 1) // 2) * ((1080 + 1) // 2) * atlas_format_sizes[t["format"]]
                           for t in hdr_manifest.get("textures", []) if "width" not in t and t.get("pooled"))
    check(hdr["textureCount"] == 10 and not hdr_manifest.get("assets"), "HDR keeps all ten former HDRColor reconstruction/exposure textures and declares no asset textures (the LUT catalog moved to the generated ColorTone include)")
    check(hdr["declaredBytes"] == hdr_grid_bytes + hdr_scaled_bytes + hdr_1x1_count * 8, "normalization grids, the half-resolution guided analysis and 1x1 temporal state have exact footprints")
    colortone = next(x for x in report["effects"] if x["id"] == "EchelonFX_ColorTone")
    colortone_policy = next(x for x in p["effects"] if x["id"] == "EchelonFX_ColorTone")
    check(not colortone_policy.get("textures") and len(colortone_policy.get("assets", [])) == 10 and colortone["declaredBytes"] == 3 * (85 * 68 * 4 + 198 * 198 * 4 + 585 * 520 * 4) + 52 * 1508 * 4, "ColorTone declares no resolution-scaled private textures; its only declared surfaces are the nine fixed-size generated LUT panel assets plus the packed film-look panel atlas EFX_ColorTone_FilmLookAtlas (52x1508 RGBA8, the 52 LUT-baked film-stock looks of the Film Look collection; all dimensionType fixed2d, so their byte contribution is resolution-independent and the resolution-scaled declaredBytes accounting stays zero)")
    # Round 7: the new fourth Detail effect (midtone-keyed wide-radius
    # luminance clarity). The texture-free Detail precedent: zero private
    # textures and zero assets - the wide gather samples the back buffer
    # through the shared ring helper inside the single composite pass - so the
    # declared footprint is the constant 1 MiB nominal floor at every
    # resolution (the cost is ALU and bandwidth, not texture footprint).
    clarity = next(x for x in report["effects"] if x["id"] == "EchelonFX_Clarity")
    clarity_policy = next(x for x in p["effects"] if x["id"] == "EchelonFX_Clarity")
    check(not clarity_policy.get("textures") and not clarity_policy.get("assets")
          and clarity["textureCount"] == 0 and clarity["declaredBytes"] == 0,
          "Clarity (round 7) declares zero private textures and zero assets - the gather-on-the-fly contract keeps the declared footprint at the constant floor; Octave Punch's second ring is ALU/bandwidth only, never a surface")
    temporal = next(x for x in report["effects"] if x["id"] == "EchelonFX_TemporalStabilization")
    temporal_policy = next(x for x in p["effects"] if x["id"] == "EchelonFX_TemporalStabilization")
    # Derive temporal storage cost from the live manifest and verify its
    # resource-ownership contract. All three TAA textures remain unpooled:
    # histories are persistent, and the frame-local resolve target must not
    # alias a matching cross-effect RGBA16F handoff such as USRR_Current.
    # ReShade matches pooled textures across effect files by descriptor, not
    # by pass lifetime; effect order is user-configurable.
    temporal_specs = temporal_policy.get("textures", [])
    temporal_specs_by_name = {spec["name"]: spec for spec in temporal_specs}
    temporal_textures_by_name = {tex["name"]: tex for tex in temporal["textures"]}
    expected_temporal_pooling = {
        "EFX_TAA_HistoryColor": False,
        "EFX_TAA_HistoryDepth": False,
        "EFX_TAA_Resolved": False,
    }
    temporal_bytes = sum(
        max(1, math.ceil(1920 * t["widthScale"])) * max(1, math.ceil(1080 * t["heightScale"]))
        * p["accounting"]["formatsBytesPerPixel"][t["format"]]
        for t in temporal_specs)
    check(set(temporal_specs_by_name) == set(expected_temporal_pooling)
          and set(temporal_textures_by_name) == set(expected_temporal_pooling)
          and all(bool(temporal_specs_by_name[name].get("pooled", False)) == pooled
                  and bool(temporal_textures_by_name[name]["pooledEligible"]) == pooled
                  for name, pooled in expected_temporal_pooling.items())
          and all(spec["widthScale"] == 1 and spec["heightScale"] == 1
                  for spec in temporal_specs),
          "temporal textures preserve persistent histories and prevent resolve scratch aliasing with pooled cross-effect handoffs")
    check(temporal["textureCount"] == len(temporal_specs)
          and temporal["declaredBytes"] == temporal_bytes,
          "temporal resource count and footprint match the manifest exactly; shared motion storage is accounted under Framework")
    gi_policy = next(x for x in p["effects"] if x["id"] == "EchelonFX_GlobalIllumination")
    usrr_current_spec = next(
        t for t in gi_policy.get("textures", [])
        if t.get("name") == "EchelonFX_USRR_Current")
    taa_resolved_spec = temporal_specs_by_name["EFX_TAA_Resolved"]
    check(
        usrr_current_spec.get("pooled") is True
        and usrr_current_spec.get("widthScale") == taa_resolved_spec.get("widthScale") == 1
        and usrr_current_spec.get("heightScale") == taa_resolved_spec.get("heightScale") == 1
        and usrr_current_spec.get("format") == taa_resolved_spec.get("format") == "RGBA16F"
        and taa_resolved_spec.get("pooled") is False,
        "TAA resolve must stay unpooled because its full-resolution RGBA16F descriptor matches the shared pooled USRR_Current handoff")
    gi_scene_spec = next(t for t in gi_policy.get("textures", []) if t.get("name") == "EchelonFX_SceneMips")
    gi_effect_report = next(x for x in report["effects"] if x["id"] == "EchelonFX_GlobalIllumination")
    gi_scene_report = next(t for t in gi_effect_report["textures"] if t["name"] == "EchelonFX_SceneMips")
    check(gi_scene_spec.get("mipLevels") == 6 and "mipChainFactor" not in gi_scene_spec,
          "GI SceneMips must declare six explicit mip levels instead of a resolution-independent multiplier")
    def _mip_chain_bytes(width: int, height: int, scale: float, levels: int, bpp: int) -> int:
        w = max(1, int(math.ceil(width * scale)))
        h = max(1, int(math.ceil(height * scale)))
        total = 0
        for level in range(levels):
            total += max(1, w // (2 ** level)) * max(1, h // (2 ** level)) * bpp
        return total
    expected_scene_1080p = _mip_chain_bytes(1920, 1080, 0.5, 6, 8)
    expected_scene_odd = _mip_chain_bytes(7681, 4321, 0.5, 6, 8)
    check(gi_scene_report["bytes"] == expected_scene_1080p
          and gi_scene_report["mipLevels"] == 6,
          "GI SceneMips 1080p estimate must sum the six actual integer mip dimensions")
    odd_report = build_report(p, 7681, 4321, {})
    odd_gi = next(x for x in odd_report["effects"] if x["id"] == "EchelonFX_GlobalIllumination")
    odd_scene = next(t for t in odd_gi["textures"] if t["name"] == "EchelonFX_SceneMips")
    check(odd_scene["bytes"] == expected_scene_odd
          and odd_scene["mipLevels"] == 6,
          "GI SceneMips odd-resolution estimate must floor each generated mip dimension independently")
    for width, height in ((640, 480), (1280, 720), (1920, 1080), (2560, 1440), (3840, 2160), (7681, 4321)):
        check(build_report(p, width, height, {})["totals"]["allWithinBudget"], f"declared budgets fit {width}x{height}")
    report4k = build_report(p, 3840, 2160, {})
    check(report4k["totals"]["allWithinBudget"], "default 4K budgets fit")
    check(not build_report(p, 3840, 2160, {"EchelonFX_Bloom": 10})["totals"]["allWithinBudget"], "custom budget violation detected")
    try:
        build_report(p, 1920, 1080, {"EchelonFX_NoSuchEffect": 1})
        check(False, "reject unknown budget override effect ID")
    except PolicyError:
        check(True, "reject unknown budget override effect ID")
    try:
        build_report({"schemaVersion": 1, "effects": [{"id": "X", "defaultBudgetMiB": True, "textures": []}]}, 1, 1, {})
        check(False, "reject boolean memory budget")
    except PolicyError:
        check(True, "reject boolean memory budget")
    tiny = build_report(p, 1, 1, {})["totals"]["declaredBytes"]
    # Independent tiny-buffer oracle: at a 1x1 output scaled textures collapse
    # to their minimum ceil dimensions, while fixed textures/assets retain
    # native size. Explicit mip chains sum each integer-halved level, including
    # depth for 3D resources; old factor-only entries retain their compatibility
    # estimate. This independently checks the estimator's minimum-size path.
    def _tiny_bytes(effect: dict[str, Any]) -> int:
        total = 0
        for t in effect.get("textures", []):
            dim = t.get("dimensionType", "scaled2d")
            if dim in ("fixed2d", "fixed3d"):
                w = int(t["width"])
                h = int(t["height"])
                depth = int(t.get("depth", 1)) if dim == "fixed3d" else 1
            else:
                w = max(1, int(math.ceil(float(t.get("widthScale", 1.0)))))
                h = max(1, int(math.ceil(float(t.get("heightScale", 1.0)))))
                depth = 1
            bpp = atlas_format_sizes[t["format"]]
            mip_levels = int(t.get("mipLevels", 1))
            if mip_levels > 1:
                total += sum(max(1, w // (2 ** level)) * max(1, h // (2 ** level))
                             * max(1, depth // (2 ** level)) * bpp
                             for level in range(mip_levels))
            else:
                total += int(round(w * h * depth * bpp * float(t.get("mipChainFactor", 1.0))))
        for a in effect.get("assets", []):
            total += int(a["width"]) * int(a["height"]) * int(a.get("depth", 1)) * atlas_format_sizes[a["format"]]
        return total
    tiny_expected = sum(_tiny_bytes(e) for e in p["effects"])
    check(tiny == tiny_expected, "tiny buffer calculation must collapse every declared texture and asset to its minimal dimensions (fixed assets at native size, scaled textures at their ceil minimum)")
    print(f"EchelonFX resource-audit self-test: {checks}/{checks} passed")
    return 0

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=None, help="codebase root (default: derived from script location)")
    parser.add_argument("--policy", type=Path, default=None, help=f"resource-policy.json path (default: {DEFAULT_POLICY})")
    parser.add_argument("--width", type=int, default=1920, help="compile output width (default: 1920)")
    parser.add_argument("--height", type=int, default=1080, help="compile output height (default: 1080)")
    parser.add_argument("--budget", action="append", default=[], metavar="EFFECT=MiB", help="override an effect's target budget; repeatable")
    parser.add_argument("--strict", "--check", action="store_true", dest="check", help="return exit code 1 when any effect exceeds its budget (--strict is the convention name; --check is a backward-compatible alias)")
    parser.add_argument("--json", action="store_true", help="write deterministic JSON report")
    parser.add_argument("--self-test", action="store_true", help="run deterministic unit/self-tests")
    args = parser.parse_args(argv)
    if args.self_test:
        return _self_test()
    overrides: dict[str, float] = {}
    try:
        for item in args.budget:
            if "=" not in item:
                raise PolicyError(f"invalid --budget {item!r}; expected EFFECT=MiB")
            name, value = item.split("=", 1)
            if not name or name in overrides:
                raise PolicyError(f"empty or duplicate budget override {name!r}")
            overrides[name] = _positive_number(float(value), f"budget override {name}")
        root = args.root if args.root is not None else ROOT
        policy_path = args.policy if args.policy is not None else root / "Shaders" / "EchelonFX" / "resource-policy.json"
        policy = _load_policy(policy_path)
        report = build_report(policy, args.width, args.height, overrides)
    except (PolicyError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print(f"EchelonFX resource budget report — {args.width}x{args.height}")
        print("Metric: conservative declared texture footprint (no pooling savings credited)")
        print(f"{'Effect':38} {'Textures':>8} {'Estimate MiB':>13} {'Budget MiB':>11} {'Status':>8}")
        for effect in report["effects"]:
            status = "PASS" if effect["withinBudget"] else "OVER"
            print(f"{effect['id']:38.38} {effect['textureCount']:8d} {effect['declaredMiB']:13.4f} {effect['budgetMiB']:11.4f} {status:>8}")
        print(f"TOTAL declared texture footprint: {report['totals']['declaredMiB']:.4f} MiB")
        print("Note: estimate excludes ReShade/driver overhead and is not a hard GPU-memory quota.")
    return 1 if args.check and not report["totals"]["allWithinBudget"] else 0

if __name__ == "__main__":
    raise SystemExit(main())
