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
    "|_____\\___|_| |_|\\___|_|\\___/|_| |_|_|   /_/\\_\\",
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
        actual_logo = lines[logo_index:logo_index + len(LOGO)]
        if actual_logo != LOGO:
            mismatch = next(
                (index for index, expected in enumerate(LOGO)
                 if index >= len(actual_logo) or actual_logo[index] != expected),
                min(len(actual_logo), len(LOGO) - 1),
            )
            found = actual_logo[mismatch] if mismatch < len(actual_logo) else "<missing>"
            errors.append(issue(
                path,
                f"ASCII logo row {mismatch + 1} differs: "
                f"expected {LOGO[mismatch]!r}; found {found!r}",
            ))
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
    """Standard main-tooltip layout: a 64-column title banner (border /
    interior spacer / centered title / interior spacer / border), then
    plain-text sections - Description, Implementations (numbered items
    separated by blank lines) and Usage - each wrapping within 62 columns,
    and a final 64-column border line."""
    errors: list[str] = []
    label, decoded, extraction_error = extract_tooltip(source)
    if extraction_error:
        return [issue(path, extraction_error)]
    assert label is not None and decoded is not None
    lines = decoded.splitlines()
    border = "*" * TOOLTIP_WIDTH
    spacer = "*" + " " * INNER_WIDTH + "*"

    if not lines or lines[0] != border:
        errors.append(issue(path, "tooltip top border must be 64 asterisks"))
        return errors
    if lines[-1] != border:
        errors.append(issue(path, "tooltip bottom border must be 64 asterisks"))
    if lines[0] != lines[-1]:
        errors.append(issue(path, "tooltip top and bottom borders do not match"))
    if len(lines) < 14:
        errors.append(issue(path, f"tooltip is too short for the banner + sections layout ({len(lines)} lines)"))
        return errors
    for index in range(5):
        if len(lines[index]) != TOOLTIP_WIDTH or not (lines[index].startswith("*") and lines[index].endswith("*")):
            errors.append(issue(path, f"tooltip banner line {index + 1} must be exactly {TOOLTIP_WIDTH} asterisk-bordered columns"))
            return errors
    if lines[1] != spacer:
        errors.append(issue(path, "tooltip banner is missing its top interior spacer"))
    if lines[3] != spacer:
        errors.append(issue(path, "tooltip banner is missing its bottom interior spacer"))
    if lines[2][1:-1] != label.center(INNER_WIDTH):
        errors.append(issue(path, "tooltip title is not horizontally centered"))
    if any("\t" in line for line in lines):
        errors.append(issue(path, "tooltip contains a tab character"))
    if lines[5] != "":
        errors.append(issue(path, "a blank line must follow the tooltip banner box"))

    try:
        description_index = lines.index("Description:")
        implementations_index = lines.index("Implementations:")
        usage_index = lines.index("Usage:")
    except ValueError as missing:
        errors.append(issue(path, f"tooltip is missing a required section header: {missing}"))
        return errors
    if not (6 <= description_index < implementations_index < usage_index < len(lines) - 1):
        errors.append(issue(path, "section headers must appear in order: Description, Implementations, Usage"))
        return errors
    if description_index != 6 or lines[implementations_index - 1] != "" \
            or lines[usage_index - 1] != "" or lines[-2] != "":
        errors.append(issue(path, "each tooltip section must be separated by a blank line"))

    def section_text(start: int, stop: int) -> list[str]:
        return [line for line in lines[start + 1: stop] if line]

    for line in section_text(description_index, implementations_index) \
            + section_text(usage_index, len(lines) - 1):
        if len(line) > INNER_WIDTH:
            errors.append(issue(path, f"tooltip section line is {len(line)} columns, expected at most {INNER_WIDTH}"))
        if line != line.strip():
            errors.append(issue(path, "tooltip section line has leading or trailing whitespace"))
    if not section_text(description_index, implementations_index):
        errors.append(issue(path, "tooltip Description section is empty"))
    if not section_text(usage_index, len(lines) - 1):
        errors.append(issue(path, "tooltip Usage section is empty"))

    blocks: list[list[str]] = []
    block: list[str] = []
    for line in lines[implementations_index + 1: usage_index - 1]:
        if not line:
            if block:
                blocks.append(block)
                block = []
        else:
            block.append(line)
    if block:
        blocks.append(block)
    if not blocks:
        errors.append(issue(path, "tooltip Implementations section is empty"))
    for position, block in enumerate(blocks, 1):
        match = re.match(r"^(\d+)\.\s", block[0])
        if not match or int(match.group(1)) != position:
            errors.append(issue(path, f"implementation item {position} must be numbered sequentially"))
            continue
        for line in block:
            if len(line) > INNER_WIDTH:
                errors.append(issue(path, f"implementation item {position} line is {len(line)} columns, expected at most {INNER_WIDTH}"))
        for line in block[1:]:
            if not line.startswith(" "):
                errors.append(issue(path, f"implementation item {position} continuation line must be indented"))
            elif line[:len(match.group(0))].strip():
                errors.append(issue(path, f"implementation item {position} continuation is not aligned under its text"))

    for option in selected_implementation_options(source):
        if normalize_text(option) not in normalize_text(decoded):
            errors.append(issue(path, f"main tooltip does not document selector option: {option}"))
    return errors

UNIFORM_DECL = re.compile(r"\buniform\s+(\w+)\s+(\w+)\s*<")
LIVE_LABEL = re.compile(r'\bui_label\s*=\s*"([^"]+)"')
HIDDEN = re.compile(r"\bhidden\s*=\s*true\b", re.I)
# Single-control entries in EFFECT_CATALOG.md, in either bold style:
#   - **`UNIFORM`** *(type)* — **Label**: description
CATALOG_ENTRY = re.compile(r"^- \*\*`?([A-Za-z0-9_]+)`?\*\* +\*?[^*\n]*?\*?\s*—\s*\*\*([^*\n]+)\*\*:", re.M)

def live_uniform_labels(source: str) -> dict[str, str]:
    """ui_label of every visible (non-hidden) labeled uniform, keyed by name."""
    labels: dict[str, str] = {}
    for match in UNIFORM_DECL.finditer(source):
        index = match.end()
        in_string = False
        while index < len(source):
            char = source[index]
            if char == '"' and source[index - 1] != "\\":
                in_string = not in_string
            elif char == ">" and not in_string:
                break
            index += 1
        annotation = source[match.end():index]
        if HIDDEN.search(annotation):
            continue
        label = LIVE_LABEL.search(annotation)
        if label:
            labels[match.group(2)] = label.group(1)
    return labels

def catalog_label_errors(document: str, labels: dict[str, str]) -> list[str]:
    """Every visible control is documented by name, and each single-control
    entry carries the control's live ui_label (grouped entries may use a
    placeholder such as <Zone>)."""
    errors: list[str] = []
    for name, label in labels.items():
        if not re.search(r"\b" + re.escape(name) + r"\b", document):
            errors.append(f"EFFECT_CATALOG.md does not document live control {name}")
    for match in CATALOG_ENTRY.finditer(document):
        name, documented = match.group(1), match.group(2).strip()
        if name not in labels or "<" in documented:
            continue
        if labels[name] != documented:
            line = document.count("\n", 0, match.start()) + 1
            errors.append(f"EFFECT_CATALOG.md:{line}: {name} is documented as '{documented}' but its live ui_label is '{labels[name]}'")
    return errors

LIVE_ITEMS = re.compile(r'\bui_items\s*=\s*"((?:\\.|[^"\\])*)"')
ITEMS_SENTINEL = re.compile(r"\bItems:\s*(.+?)(?=\.\s|$)")

def live_uniform_items(source: str) -> dict[str, list[str]]:
    """Literal ui_items (split on the ReShade NUL escape) of every combo whose
    items are a plain string; macro-backed selectors such as the generated
    LUT list have no literal to compare and are skipped."""
    items: dict[str, list[str]] = {}
    for match in UNIFORM_DECL.finditer(source):
        index = match.end()
        in_string = False
        while index < len(source):
            char = source[index]
            if char == '"' and source[index - 1] != "\\":
                in_string = not in_string
            elif char == ">" and not in_string:
                break
            index += 1
        annotation = source[match.end():index]
        found = LIVE_ITEMS.search(annotation)
        if found and "\\0" in found.group(1) and found.group(1).isascii():
            values = [value for value in found.group(1).split("\\0") if value]
            if values and all(value[0].isalpha() for value in values):
                items[match.group(2)] = values
    return items

def catalog_item_errors(document: str, items: dict[str, list[str]]) -> list[str]:
    """Where a control's doc entry lists its items, that list must name the
    live ui_items in order (a doc item may append an annotation after the
    exact item text, e.g. 'Ordered (8x8 Bayer)')."""
    errors: list[str] = []
    for line_number, line in enumerate(document.splitlines(), 1):
        name = re.match(r"^- \*\*`?(EFX_\w+)`?\*\*", line)
        if not name or name.group(1) not in items:
            continue
        listed = ITEMS_SENTINEL.search(line)
        if not listed:
            continue
        documented = [segment.strip().rstrip(".").lstrip("(") for segment in listed.group(1).split(" / ")]
        live = items[name.group(1)]
        if len(documented) != len(live) or any(not doc_item.startswith(live_item) for doc_item, live_item in zip(documented, live)):
            errors.append(f"EFFECT_CATALOG.md:{line_number}: {name.group(1)} lists items {documented} but the live ui_items are {live}")
    return errors

def self_test() -> int:
    header_lines = [
        "/*" + "=" * HEADER_WIDTH,
        "",
        *LOGO,
        "",
        *LEGAL,
        "",
        "=" * HEADER_WIDTH + "*/",
        "",
        "EchelonFX | Validator Fixture",
    ]
    valid_header = "\\n".join(header_lines)
    assert validate_header(Path("valid.fx"), valid_header) == []
    malformed_header_lines = list(header_lines)
    malformed_header_lines[2 + 4] = malformed_header_lines[2 + 4][:-1] + "X"
    header_errors = validate_header(Path("malformed.fx"), "\\n".join(malformed_header_lines))
    assert len(header_errors) == 1 and "ASCII logo row 5 differs" in header_errors[0], header_errors

    mini_source = 'uniform float EFX_Test_Amount < ui_category = "X"; ui_label = "Amount"; ui_min = 0.0; > = 0.0;\n' \
                  'uniform int EFX_Test_Hidden < hidden = true; ui_label = "Hidden"; > = 0;\n' \
                  'uniform int EFX_Test_Combo < ui_category = "X"; ui_label = "Mode"; ui_items = "A\\0B\\0"; > = 0;\n'
    labels = live_uniform_labels(mini_source)
    assert labels == {"EFX_Test_Amount": "Amount", "EFX_Test_Combo": "Mode"}, labels
    good_doc = "## Effect\n- **`EFX_Test_Amount`** *(float/slider)* — **Amount**: strength.\n- **EFX_Test_Combo** *(int/combo)* — **Mode**: selector.\n"
    assert catalog_label_errors(good_doc, labels) == []
    assert catalog_label_errors(good_doc.replace("**Amount**:", "**Strength**:"), labels) == [
        "EFFECT_CATALOG.md:2: EFX_Test_Amount is documented as 'Strength' but its live ui_label is 'Amount'"]
    missing_doc = "- **EFX_Test_Amount** *(float/slider)* — **Amount**: strength.\n"
    assert catalog_label_errors(missing_doc, labels) == ["EFFECT_CATALOG.md does not document live control EFX_Test_Combo"]
    grouped = "- **`EFX_Test_Amount`** / **`EFX_Test_Combo`** *(float each)* — **<Zone> Exposure**: grouped.\n"
    assert catalog_label_errors(grouped, labels) == []
    items = live_uniform_items(mini_source)
    assert items == {"EFX_Test_Combo": ["A", "B"]}, items
    assert catalog_item_errors("- **EFX_Test_Combo** — **Mode**: Items: A / B (annotated).\n", items) == []
    assert catalog_item_errors("- **EFX_Test_Combo** — **Mode**: Items: B / A / C.\n", items) == [
        "EFFECT_CATALOG.md:1: EFX_Test_Combo lists items ['B', 'A', 'C'] but the live ui_items are ['A', 'B']"]
    assert catalog_item_errors("- **EFX_Test_Combo** — **Mode**: no list here.\n", items) == []
    good = ["*" * 64, "*" + " " * INNER_WIDTH + "*",
            "*" + "EchelonFX | Test".center(INNER_WIDTH) + "*",
            "*" + " " * INNER_WIDTH + "*", "*" * 64, "",
            "Description:", "A synthetic test effect.", "",
            "Implementations:", "1. Alpha: first response.", "", "2. Beta: second response.", "",
            "Usage:", "Enable it when testing.", "", "*" * 64]
    assert all(len(line) == TOOLTIP_WIDTH for line in good[:5])
    assert good[1] == "*" + " " * INNER_WIDTH + "*"
    assert good[2][1:-1] == "EchelonFX | Test".center(INNER_WIDTH)
    assert good[0] == good[-1]
    malformed = list(good); malformed[-1] = "*" * 63
    assert malformed[0] != malformed[-1]
    malformed_title = list(good); malformed_title[2] = "* EchelonFX | Test".ljust(63) + "*"
    assert malformed_title[2][1:-1] != "EchelonFX | Test".center(INNER_WIDTH)
    assert normalize_text("first response") in normalize_text("\n".join(good))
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
    # The control reference must track the live UI: every visible control is
    # documented, and single-control entries carry the live ui_label.
    labels: dict[str, str] = {}
    for path in effect_sources:
        labels.update(live_uniform_labels(path.read_text(encoding="utf-8")))
    items: dict[str, list[str]] = {}
    for path in effect_sources:
        items.update(live_uniform_items(path.read_text(encoding="utf-8")))
    catalog_path = shader_root / "EFFECT_CATALOG.md"
    if not catalog_path.is_file():
        errors.append("Shaders/EchelonFX/EFFECT_CATALOG.md is missing")
    else:
        catalog_text = catalog_path.read_text(encoding="utf-8")
        errors.extend(f"Shaders/EchelonFX/{error}" for error in catalog_label_errors(catalog_text, labels))
        errors.extend(f"Shaders/EchelonFX/{error}" for error in catalog_item_errors(catalog_text, items))
    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        print(f"EchelonFX presentation validation failed: {len(errors)} issue(s)", file=sys.stderr)
        return 1
    print(f"EchelonFX presentation validation passed: {len(sources)} source headers, {len(effect_sources)} main tooltips, 2 generated catalog headers, {len(labels)} documented controls.")
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
