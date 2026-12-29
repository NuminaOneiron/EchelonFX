#!/usr/bin/env python3
"""Validate standardized EchelonFX source headers and main technique tooltips."""
from __future__ import annotations
import argparse
import ast
import re
import sys
from pathlib import Path

HEADER_WIDTH = 79
TOOLTIP_WIDTH = 64
INNER_WIDTH = TOOLTIP_WIDTH - 2
BS = chr(92)
LOGO = [
    " _____     _          _             _______  __",
    "| ____|___| |__   ___| | ___  _ __ |  ___" + BS + " " + BS + "/ /",
    "|  _| / __| '_ " + BS + " / _ " + BS + " |/ _ " + BS + "| '_ " + BS + "| |_   " + BS + "  /",
    "| |__| (__| | | |  __/ | (_) | | | |  _|  /  " + BS,
    "|_____" + BS + "___|_| |_|" + BS + "___/|_|" + BS + "___/|_| |_|_|   /_/" + BS + "_" + BS,
]
LEGAL = [
    "MIT License", "", "Copyright (c) 2026 Numina Oneiron", "",
    'THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR',
    "IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,",
    "FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE",
    "AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER",
    "LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,",
    "OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE",
    "SOFTWARE.",
]

def issue(path: Path, message: str) -> str:
    return f"{path.as_posix()}: {message}"

def extract_header(source: str) -> str | None:
    match = re.match(r"/\*.*?\*/", source, flags=re.S)
    return match.group(0) if match else None

def validate_header(path: Path, source: str) -> list[str]:
    errors: list[str] = []
    header = extract_header(source)
    if header is None:
        return [issue(path, "missing leading block-comment header")]
    lines = header.splitlines()
    if lines[0] != "/*" + "=" * HEADER_WIDTH:
        errors.append(issue(path, "opening separator must be /* plus 79 equals signs"))
    if lines[-1] != "=" * HEADER_WIDTH + "*/":
        errors.append(issue(path, "closing separator must be 79 equals signs plus */"))
    for index, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith("=") and set(stripped.rstrip("*/")) == {"="}:
            expected = "=" * HEADER_WIDTH
            if index == 0:
                expected = "/*" + expected
            elif index == len(lines) - 1:
                expected += "*/"
            if line != expected:
                errors.append(issue(path, f"header separator at line {index + 1} has inconsistent width/alignment"))
    try:
        logo_index = lines.index(LOGO[0])
        if lines[logo_index:logo_index + len(LOGO)] != LOGO:
            errors.append(issue(path, "ASCII logo does not match the standard EchelonFX logo"))
    except ValueError:
        errors.append(issue(path, "ASCII logo is missing"))
    if not any(lines[offset:offset + len(LEGAL)] == LEGAL for offset in range(len(lines))):
        errors.append(issue(path, "MIT license/copyright notice differs from the required text"))
    if not re.search(r"^EchelonFX\s*\|\s*.+$", header, flags=re.M):
        errors.append(issue(path, "missing EchelonFX source title"))
    if "\t" in header:
        errors.append(issue(path, "header contains a tab character"))
    return errors

def extract_tooltip(source: str) -> tuple[str | None, str | None, str | None]:
    technique = re.search(r"technique\s+EchelonFX_\w+\s*<([\s\S]*?)\n\s*>\s*\n\s*\{", source)
    if not technique:
        return None, None, "missing EchelonFX technique"
    body = technique.group(1)
    label = re.search(r'\bui_label\s*=\s*"([^"]+)"', body)
    tooltip = re.search(r'\bui_tooltip\s*=\s*((?:\s*"(?:\\.|[^"\\])*"\s*)+);', body)
    if not label:
        return None, None, "main technique has no ui_label"
    if not tooltip:
        return None, None, "main technique has no ui_tooltip string"
    literals = re.findall(r'"(?:\\.|[^"\\])*"', tooltip.group(1))
    try:
        decoded = "".join(ast.literal_eval(item) for item in literals)
    except (SyntaxError, ValueError) as exc:
        return label.group(1), None, f"main tooltip string literals cannot be decoded: {exc}"
    return label.group(1), decoded, None

def normalize_text(value: str) -> str:
    return " ".join(value.split())

def selected_implementation_options(source: str) -> list[str]:
    declarations = re.finditer(r"uniform\s+\w+\s+\w+\s*<([\s\S]*?)>", source)
    parsed: list[tuple[str, str, list[str]]] = []
    for declaration in declarations:
        metadata = declaration.group(1)
        label = re.search(r'\bui_label\s*=\s*"([^"]+)"', metadata)
        category = re.search(r'\bui_category\s*=\s*"([^"]+)"', metadata)
        items = re.search(r'\bui_items\s*=\s*"((?:\\.|[^"\\])*)"', metadata)
        if not label or not category or not items:
            continue
        if label.group(1) not in {"Implementation", "Output Mode"}:
            continue
        values = [value for value in items.group(1).split(r"\0") if value]
        parsed.append((label.group(1), category.group(1), values))
    primary_category = next(
        (category for label, category, _ in parsed
         if label == "Implementation" and category not in {"Film Grain", "Chromatic Aberration"}),
        None,
    )
    selected: list[str] = []
    for label, category, values in parsed:
        if label == "Output Mode" or category == primary_category or (
            label == "Implementation" and category in {"Ray Tracing", "Tone Mapping"}
        ):
            selected.extend(values)
    return list(dict.fromkeys(selected))

def validate_tooltip(path: Path, source: str) -> list[str]:
    errors: list[str] = []
    label, decoded, extraction_error = extract_tooltip(source)
    if extraction_error:
        return [issue(path, extraction_error)]
    assert label is not None and decoded is not None
    lines = decoded.splitlines()
    if not lines or lines[0] != "*" * TOOLTIP_WIDTH:
        errors.append(issue(path, "tooltip top border must be 64 asterisks"))
    if not lines or lines[-1] != "*" * TOOLTIP_WIDTH:
        errors.append(issue(path, "tooltip bottom border must be 64 asterisks"))
    if lines and lines[0] != lines[-1]:
        errors.append(issue(path, "tooltip top and bottom borders do not match"))
    for index, line in enumerate(lines, 1):
        if len(line) != TOOLTIP_WIDTH:
            errors.append(issue(path, f"tooltip line {index} is {len(line)} columns, expected {TOOLTIP_WIDTH}"))
        if not line.startswith("*") or not line.endswith("*"):
            errors.append(issue(path, f"tooltip line {index} is missing its side borders"))
        if "\t" in line:
            errors.append(issue(path, f"tooltip line {index} contains a tab"))
    if len(lines) > 2 and lines[1] != "*" + " " * INNER_WIDTH + "*":
        errors.append(issue(path, "tooltip banner is missing its top interior spacer"))
    if len(lines) > 2 and lines[2][1:-1] != label.center(INNER_WIDTH):
        errors.append(issue(path, "tooltip title is not horizontally centered"))
    if not any(line.startswith("* Description:") for line in lines):
        errors.append(issue(path, "tooltip is missing the Description section"))
    if not any(line.startswith("* Implementations:") for line in lines):
        errors.append(issue(path, "tooltip is missing the Implementations section"))
    for option in selected_implementation_options(source):
        if normalize_text(option) not in normalize_text(decoded):
            errors.append(issue(path, f"main tooltip does not document selector option: {option}"))
    return errors

def self_test() -> int:
    good = ["*" * 64, "*" + " " * INNER_WIDTH + "*",
            "*" + "EchelonFX | Test".center(INNER_WIDTH) + "*",
            "*" + " Description:".ljust(INNER_WIDTH) + "*",
            "*" + " Implementations:".ljust(INNER_WIDTH) + "*", "*" * 64]
    assert all(len(line) == TOOLTIP_WIDTH for line in good)
    assert good[1] == "*" + " " * INNER_WIDTH + "*"
    assert good[2][1:-1] == "EchelonFX | Test".center(INNER_WIDTH)
    assert good[0] == good[-1]
    malformed = list(good); malformed[-1] = "*" * 63
    assert malformed[0] != malformed[-1]
    malformed_title = list(good); malformed_title[2] = "* EchelonFX | Test".ljust(63) + "*"
    assert malformed_title[2][1:-1] != "EchelonFX | Test".center(INNER_WIDTH)
    print("EchelonFX presentation validator self-test passed")
    return 0

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    shader_root = args.root / "Shaders" / "EchelonFX"
    sources = sorted(path for path in shader_root.rglob("*")
                     if path.is_file() and path.suffix in {".fx", ".fxh"})
    errors: list[str] = []
    effect_sources = [path for path in sources if path.suffix == ".fx"]
    for path in sources:
        try:
            source = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError) as exc:
            errors.append(issue(path.relative_to(args.root), f"cannot read UTF-8 source: {exc}"))
            continue
        relative = path.relative_to(args.root)
        errors.extend(validate_header(relative, source))
        if path.suffix == ".fx":
            errors.extend(validate_tooltip(relative, source))
    required = {
        "Shaders/EchelonFX/Catalogs/EchelonFX_DirtCatalog.fxh",
        "Shaders/EchelonFX/Catalogs/EchelonFX_LUTCatalog.fxh",
    }
    found = {path.relative_to(args.root).as_posix() for path in sources}
    if not required.issubset(found):
        errors.append("missing generated EchelonFX catalog header(s)")
    if len(effect_sources) != 21:
        errors.append(f"expected 21 EchelonFX .fx sources (20 effects plus Framework), found {len(effect_sources)}")
    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        print(f"EchelonFX presentation validation failed: {len(errors)} issue(s)", file=sys.stderr)
        return 1
    print(f"EchelonFX presentation validation passed: {len(sources)} source headers, {len(effect_sources)} main tooltips, 2 generated catalog headers.")
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
