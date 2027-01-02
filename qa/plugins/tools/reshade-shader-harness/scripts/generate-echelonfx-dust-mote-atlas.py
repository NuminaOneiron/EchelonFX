#!/usr/bin/env python3
"""Generate the Volumetric Dust mote sprite atlases.

Writes Textures/EchelonFX/EFX_DustMoteSet.png (4x4 tiles of 64x64 RGBA8:
alpha = smooth hole-free grain coverage, RGB = softly shaded warm albedo)
and EFX_Dust_MoteNormalSet.png (same layout, RGB = tangent-space dome normal
in view axes, A = 255), plus a provenance JSON beside each atlas.

The shader maps the particle's local footprint onto the tile so that the
procedural falloff zone (normalized distance 0.58..1) overlaps the sprite's
soft rim; particles whose lattice cell spans only a few pixels blend toward
the mean coverage reported here (EFX_DUST_SPRITE_MEAN_COVERAGE).

Usage: python3 qa/plugins/tools/reshade-shader-harness/scripts/generate-echelonfx-dust-mote-atlas.py \
           [--root REPO_ROOT] [--check]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import struct
import sys
import zlib
from pathlib import Path

TILE = 64
TILES = 4
ATLAS = TILE * TILES
RADIUS_PX = 31.0          # sprite rim radius in tile pixels (1 px margin)
CORE_RADIUS = 0.45        # fully covered inner fraction of the rim radius
ALBEDO = (0.82, 0.80, 0.76)
GENERATOR = "qa/plugins/tools/reshade-shader-harness/scripts/generate-echelonfx-dust-mote-atlas.py"


def tile_seed(index: int) -> int:
    """Deterministic per-tile seed (integer mix, no RNG dependency)."""
    x = (index + 1) * 0x9E3779B1 & 0xFFFFFFFF
    x ^= x >> 16
    x = (x * 0x85EBCA6B) & 0xFFFFFFFF
    x ^= x >> 13
    x = (x * 0xC2B2AE35) & 0xFFFFFFFF
    x ^= x >> 16
    return x & 0xFFFFFFFF


def unit(seed: int, channel: int) -> float:
    """Hash channel to [0, 1)."""
    h = tile_seed(seed * 31 + channel * 7 + 5)
    return h / 4294967296.0


def smoothstep(edge0: float, edge1: float, x: float) -> float:
    t = min(max((x - edge0) / (edge1 - edge0), 0.0), 1.0)
    return t * t * (3.0 - 2.0 * t)


def silhouette_terms(index: int) -> tuple[float, float, float, float, float, float]:
    s = tile_seed(index)
    # Three low-frequency harmonics; the summed amplitude stays below 6% so
    # the grain stays round and the radial alpha profile stays monotone.
    return (0.030 * math.sin(2.0 * math.pi * unit(s, 1)),
            0.9 + 0.2 * unit(s, 2), 0.022 * math.sin(2.0 * math.pi * unit(s, 3)),
            1.7 + 0.6 * unit(s, 4), 0.012 * math.sin(2.0 * math.pi * unit(s, 5)),
            2.6 + 1.1 * unit(s, 6))


def effective_radius(dx: float, dy: float, terms) -> float:
    r = math.hypot(dx, dy) / RADIUS_PX
    a1, f1, a2, f2, a3, f3 = terms
    theta = math.atan2(dy, dx)
    shape = 1.0 + a1 * math.sin(theta + f1) + a2 * math.sin(2.0 * theta + f2) \
        + a3 * math.sin(3.0 * theta + f3)
    return r / max(shape, 0.5)


def alpha_profile(r_eff: float) -> float:
    if r_eff >= 1.0:
        return 0.0
    if r_eff <= CORE_RADIUS:
        return 1.0
    return smoothstep(1.0, CORE_RADIUS, r_eff)


def procedural_weight(r_eff: float) -> float:
    """Zero-softness particle falloff squared (the shader's default profile)."""
    if r_eff >= 1.0:
        return 0.0
    falloff = 1.0 - smoothstep(0.58, 1.0, r_eff)
    return falloff * falloff


def encode_png(rgba: bytes) -> bytes:
    """Deterministic PNG encode (filter none, deflate level 9)."""
    raw = bytearray()
    for y in range(ATLAS):
        raw.append(0)  # filter: none
        raw.extend(rgba[y * ATLAS * 4:(y + 1) * ATLAS * 4])

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", ATLAS, ATLAS, 8, 6, 0, 0, 0)) \
        + chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b"")


def decode_png(path: Path) -> bytes:
    """Minimal stdlib PNG reader for the 8-bit RGBA non-interlaced output this
    generator (or the harness PNG optimizer) produces; returns raw RGBA rows."""
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"{path}: not a PNG"
    idat = bytearray()
    width = height = 0
    pos = 8
    while pos < len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        tag = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + length]
        if tag == b"IHDR":
            width, height, depth, color, _, _, interlace = struct.unpack(">IIBBBBB", body)
            assert depth == 8 and color == 6 and interlace == 0, f"{path}: unsupported PNG layout"
        elif tag == b"IDAT":
            idat.extend(body)
        pos += 12 + length
    raw = zlib.decompress(bytes(idat))
    stride = width * 4
    out = bytearray(height * stride)
    prior = bytearray(stride)
    for y in range(height):
        row = raw[y * (stride + 1):(y + 1) * (stride + 1)]
        kind = row[0]
        cur = bytearray(row[1:])
        for x in range(stride):
            a_ = cur[x - 4] if x >= 4 else 0
            b_ = prior[x]
            c_ = prior[x - 4] if x >= 4 else 0
            if kind == 1:
                cur[x] = (cur[x] + a_) & 0xFF
            elif kind == 2:
                cur[x] = (cur[x] + b_) & 0xFF
            elif kind == 3:
                cur[x] = (cur[x] + ((a_ + b_) >> 1)) & 0xFF
            elif kind == 4:
                pa, pb, pc = abs(b_ - c_), abs(a_ - c_), abs(a_ + b_ - 2 * c_)
                pred = a_ if (pa <= pb and pa <= pc) else (b_ if pb <= pc else c_)
                cur[x] = (cur[x] + pred) & 0xFF
        out[y * stride:(y + 1) * stride] = cur
        prior = cur
    return bytes(out)


def build() -> tuple[bytes, bytes, float]:
    sprite = bytearray(ATLAS * ATLAS * 4)
    normal = bytearray(ATLAS * ATLAS * 4)
    heights: list[list[list[float]]] = []
    weight_sum = 0.0
    coverage_sum = 0.0

    for index in range(TILES * TILES):
        terms = silhouette_terms(index)
        # Per-tile albedo varies in luminance (plus a trace of warmth) so the
        # swarm stays warm-neutral without visibly tinted outliers.
        luminance = 0.97 + 0.06 * unit(tile_seed(index), 8)
        warmth = 0.01 * (unit(tile_seed(index), 9) - 0.5)
        tint = (ALBEDO[0] * (luminance + warmth), ALBEDO[1] * luminance, ALBEDO[2] * (luminance - warmth))
        height = [[0.0] * TILE for _ in range(TILE)]
        row, col = divmod(index, TILES)
        for y in range(TILE):
            for x in range(TILE):
                r_eff = effective_radius(x + 0.5 - TILE * 0.5, y + 0.5 - TILE * 0.5, terms)
                a = alpha_profile(r_eff)
                height[y][x] = math.sqrt(max(0.0, 1.0 - min(r_eff, 1.0) ** 2)) if r_eff < 1.0 else 0.0
                # Procedural-weight mean coverage: the sprite's energy over the
                # particle's own density profile (the sub-pixel blend target).
                w = procedural_weight(r_eff)
                weight_sum += w
                coverage_sum += w * a
                shade = 0.86 + 0.14 * max(0.0, 1.0 - min(r_eff, 1.0) ** 2)
                offset = ((row * TILE + y) * ATLAS + (col * TILE + x)) * 4
                sprite[offset] = int(round(255 * min(tint[0] * shade, 1.0)))
                sprite[offset + 1] = int(round(255 * min(tint[1] * shade, 1.0)))
                sprite[offset + 2] = int(round(255 * min(tint[2] * shade, 1.0)))
                sprite[offset + 3] = int(round(255 * a))
        heights.append(height)

    # Tangent-space normals from the hemisphere height field (central
    # differences in pixel units). The shader maps +v to the view +y axis, so
    # the (u, v) gradient components are already in view axes.
    slope_scale = 12.0
    for index in range(TILES * TILES):
        height = heights[index]
        row, col = divmod(index, TILES)
        for y in range(TILE):
            for x in range(TILE):
                ym, yp = max(y - 1, 0), min(y + 1, TILE - 1)
                xm, xp = max(x - 1, 0), min(x + 1, TILE - 1)
                dhdu = (height[y][xp] - height[y][xm]) / max(xp - xm, 1)
                dhdv = (height[yp][x] - height[ym][x]) / max(yp - ym, 1)
                nx, ny = -dhdu * slope_scale, -dhdv * slope_scale
                mag = math.hypot(nx, ny)
                if mag > 0.85:
                    nx, ny = nx * 0.85 / mag, ny * 0.85 / mag
                inv = 1.0 / math.sqrt(nx * nx + ny * ny + 1.0)
                offset = ((row * TILE + y) * ATLAS + (col * TILE + x)) * 4
                normal[offset] = int(round(255 * (nx * inv * 0.5 + 0.5)))
                normal[offset + 1] = int(round(255 * (ny * inv * 0.5 + 0.5)))
                normal[offset + 2] = int(round(255 * (inv * 0.5 + 0.5)))
                normal[offset + 3] = 255

    return bytes(sprite), bytes(normal), coverage_sum / max(weight_sum, 1.0)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=None, help="repository root (default: auto-detect)")
    parser.add_argument("--check", action="store_true", help="verify the committed atlases match the generator output")
    args = parser.parse_args()
    root = Path(args.root).resolve() if args.root else Path(__file__).resolve().parents[5]
    textures = root / "Textures" / "EchelonFX"
    sprite_path = textures / "EFX_DustMoteSet.png"
    normal_path = textures / "EFX_DustMoteNormalSet.png"
    sprite, normal, mean_coverage = build()
    sprite_png, normal_png = encode_png(sprite), encode_png(normal)

    # The harness PNG optimizer may re-encode the committed files (different
    # filter/deflate bytes, identical pixels), so the check compares pixels.
    matches = sprite_path.is_file() and normal_path.is_file() \
        and decode_png(sprite_path) == sprite and decode_png(normal_path) == normal
    if args.check:
        if not matches:
            print("dust mote atlases differ from generator output; rerun the generator", file=sys.stderr)
            return 1
        print(f"dust mote atlases in sync (mean coverage {mean_coverage:.4f})")
        return 0

    textures.mkdir(parents=True, exist_ok=True)
    sprite_path.write_bytes(sprite_png)
    normal_path.write_bytes(normal_png)
    common = {
        "generator": GENERATOR,
        "tileSize": TILE,
        "tilesPerRow": TILES,
        "radiusPx": RADIUS_PX,
        "coreRadius": CORE_RADIUS,
        "meanCoverage": round(mean_coverage, 4),
        "shaderConstant": "EFX_DUST_SPRITE_MEAN_COVERAGE",
        "license": "MIT (EchelonFX, Numina Oneiron) - procedurally generated",
    }
    (textures / "EFX_DustMoteSet.provenance.json").write_text(json.dumps({
        "atlas": "Textures/EchelonFX/EFX_DustMoteSet.png",
        "sha256": hashlib.sha256(sprite_png).hexdigest(),
        "pixelSha256": hashlib.sha256(sprite).hexdigest(),
        "layout": "RGBA8 4x4 tiles of 64x64; A = coverage (1 inside the core, smooth monotone rim), RGB = warm albedo with soft sphere shading",
        **common,
    }, indent=1) + "\n", encoding="utf-8")
    (textures / "EFX_DustMoteNormalSet.provenance.json").write_text(json.dumps({
        "atlas": "Textures/EchelonFX/EFX_DustMoteNormalSet.png",
        "sha256": hashlib.sha256(normal_png).hexdigest(),
        "pixelSha256": hashlib.sha256(normal).hexdigest(),
        "layout": "RGBA8 4x4 tiles of 64x64; RGB = tangent-space hemisphere normal in view axes encoded to [0,1], A = 255",
        **common,
    }, indent=1) + "\n", encoding="utf-8")
    print(f"wrote {sprite_path.name} and {normal_path.name}; mean coverage {mean_coverage:.4f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
