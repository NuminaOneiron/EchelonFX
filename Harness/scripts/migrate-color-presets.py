#!/usr/bin/env python3
"""Migrate EchelonFX color-preset IDs in ReShade INI presets.

The six shared picker entries changed from
  Natural, Chroma, Source, Warm, Cold, Custom
to
  Natural, Chroma, Chromaticity Luma, Luminance Hue, Source, Custom.

This tool is dry-run by default. Pass --apply to create a one-time backup and
rewrite only the affected uniform values. Existing Color controls are never
modified. A marker comment makes a second run on the same INI a no-op.
"""

from __future__ import annotations

import argparse
import re
import shutil
import sys
from pathlib import Path

MARKER = "; EchelonFX color preset IDs migrated to v2"
STANDARD_MAP = {0: 0, 1: 1, 2: 4, 3: 2, 4: 3, 5: 5}
TEXTURE_MAP = {0: 0, 1: 1, 2: 2, 3: 5, 4: 3, 5: 4, 6: 6}

# Section names are ReShade effect filenames. Texture-mode selectors have a
# local leading Texture item; all other selectors use the six shared IDs.
SELECTORS: dict[str, dict[str, dict[int, int]]] = {
    "echelonfx_adaptivelens.fx": {
        "EFX_AL_AmbientDirtTintMode": TEXTURE_MAP,
        "EFX_AL_DirtTintMode": TEXTURE_MAP,
        "EFX_AL_SpriteTintMode": STANDARD_MAP,
        "EFX_AL_AnamorphicTintMode": STANDARD_MAP,
    },
    "echelonfx_depthoffield.fx": {
        "EFX_DOF_BokehTintMode": STANDARD_MAP,
    },
    "echelonfx_volumetricdust.fx": {
        "EFX_Dust_Haze_ColorPreset": STANDARD_MAP,
        "EFX_Dust_Mote_ColorPreset": STANDARD_MAP,
    },
    "echelonfx_volumetricfog.fx": {
        "EFX_Fog_ColorPreset": STANDARD_MAP,
    },
    "echelonfx_virtuallights.fx": {
        "EFX_VL_Light1ColorPreset": STANDARD_MAP,
        "EFX_VL_Light2ColorPreset": STANDARD_MAP,
        "EFX_VL_Light3ColorPreset": STANDARD_MAP,
    },
}


def migrate_ini_text(text: str) -> tuple[str, int]:
    """Return migrated INI text and the number of changed uniform values."""
    if MARKER in text:
        return text, 0

    newline = "\r\n" if "\r\n" in text else "\n"
    current_section = ""
    output: list[str] = []
    changed = 0

    for line in text.splitlines(keepends=True):
        section_match = re.match(r"^\s*\[([^]]+)\]\s*(?:[;#].*)?(?:\r?\n)?$", line)
        if section_match:
            current_section = section_match.group(1).strip().casefold()
            output.append(line)
            continue

        section_selectors = SELECTORS.get(current_section)
        if section_selectors:
            key_match = re.match(r"^(\s*)([A-Za-z_][A-Za-z0-9_]*)(\s*=\s*)(.*?)(\r?\n)?$", line)
            if key_match:
                indent, key, equals, rhs, ending = key_match.groups()
                mapping = section_selectors.get(key)
                value_match = re.match(r"^([+-]?\d+)(\s*(?:[;#].*)?)$", rhs)
                if mapping and value_match:
                    old_value = int(value_match.group(1))
                    if old_value in mapping:
                        new_value = mapping[old_value]
                        if new_value != old_value:
                            rhs = str(new_value) + value_match.group(2)
                            changed += 1
                        output.append(indent + key + equals + rhs + (ending or ""))
                        continue

        output.append(line)

    if changed == 0:
        return text, 0
    return MARKER + newline + "".join(output), changed


def self_test() -> None:
    assert [STANDARD_MAP[i] for i in range(6)] == [0, 1, 4, 2, 3, 5]
    assert [TEXTURE_MAP[i] for i in range(7)] == [0, 1, 2, 5, 3, 4, 6]
    sample = (
        "[EchelonFX_VolumetricFog.fx]\n"
        "EFX_Fog_ColorPreset=2\n"
        "[EchelonFX_AdaptiveLens.fx]\n"
        "EFX_AL_DirtTintMode=3\n"
        "EFX_AL_SpriteTintMode=2\n"
    )
    migrated, count = migrate_ini_text(sample)
    assert count == 3
    assert "EFX_Fog_ColorPreset=4" in migrated
    assert "EFX_AL_DirtTintMode=5" in migrated
    assert "EFX_AL_SpriteTintMode=4" in migrated
    again, second_count = migrate_ini_text(migrated)
    assert again == migrated and second_count == 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("presets", nargs="*", type=Path, help="ReShade .ini preset file(s)")
    parser.add_argument("--apply", action="store_true", help="write changes after creating a .bak backup")
    parser.add_argument("--self-test", action="store_true", help="run mapping and idempotence tests")
    args = parser.parse_args()

    if args.self_test:
        self_test()
        print("Color preset migration self-test: PASS")
        if not args.presets:
            return 0

    if not args.presets:
        parser.error("provide one or more ReShade .ini files, or use --self-test")

    result = 0
    for preset in args.presets:
        if not preset.is_file():
            print(f"ERROR: preset not found: {preset}", file=sys.stderr)
            result = 1
            continue

        raw = preset.read_bytes()
        bom = raw.startswith(b"\xef\xbb\xbf")
        text = raw[3:].decode("utf-8") if bom else raw.decode("utf-8")
        migrated, count = migrate_ini_text(text)

        if count == 0:
            print(f"{preset}: already migrated / no matching legacy values")
            continue

        if args.apply:
            backup = preset.with_name(preset.name + ".before-color-presets-v2.bak")
            if backup.exists():
                print(f"ERROR: backup already exists; refusing to overwrite: {backup}", file=sys.stderr)
                result = 1
                continue
            shutil.copy2(preset, backup)
            preset.write_bytes((b"\xef\xbb\xbf" if bom else b"") + migrated.encode("utf-8"))
            print(f"{preset}: migrated {count} value(s); backup: {backup}")
        else:
            print(f"{preset}: would migrate {count} value(s) (dry run; pass --apply to write)")

    return result


if __name__ == "__main__":
    raise SystemExit(main())
