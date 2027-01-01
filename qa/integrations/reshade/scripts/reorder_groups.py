#!/usr/bin/env python3
"""Reorder ui_category blocks in EchelonFX effect files to the required order.

Required settings-group order (per the EchelonFX spec):
  1. [EFFECT_PRIMARY_GROUP_NAME]   (first - stays in place)
  2. Ray Tracing        (where applicable)
  3. Adaptive Sampling  (where applicable)
  4. [Effect-specific settings groups]
  5. Blending
  6. Film Grain         (where applicable)
  7. Depth Buffer
  8. Motion Vectors     (where applicable)
  9. Chromatic Aberration (where applicable)
 10. Debanding & Dithering
 11. Debug

This script parses the uniform declarations, groups them by category into
contiguous blocks (each with its preceding comment header and any trailing
hidden uniforms), and reorders the non-primary blocks to match the required
relative order. The primary group always stays first.
"""
import re
import sys

SHARED_ORDER = [
    "Ray Tracing",
    "Adaptive Sampling",
    "Blending",
    "Film Grain",
    "Depth Buffer",
    "Motion Vectors",
    "Chromatic Aberration",
    "Debanding & Dithering",
    "Debug",
]


def category_of(line):
    m = re.search(r'ui_category\s*=\s*"([^"]+)"', line)
    return m.group(1) if m else None


def is_uniform_start(line):
    """True if this line starts a uniform declaration."""
    return re.match(r'\s*uniform\b', line) is not None


# Back-compat alias used by older call sites.
is_uniform = is_uniform_start


def is_comment_or_blank(line):
    s = line.strip()
    return s == '' or s.startswith('//')


def find_annotation_close(line):
    """Find the position of the '>' that closes a uniform annotation block,
    or None if this line does not contain the closing bracket outside a string.

    The closing '>' is outside any string literal and is followed by '',
    ';', or '= ...' (the optional default value and terminating semicolon).
    '>' characters inside tooltip strings (e.g. "rayDepth > sceneDepth") are
    correctly ignored because they occur while in_string is True.
    """
    in_string = False
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if ch == '\\' and in_string:
            i += 2  # skip escaped char inside string
            continue
        if ch == '"':
            in_string = not in_string
        elif ch == '>' and not in_string:
            rest = line[i + 1:].strip()
            if rest == '' or rest.startswith(';') or rest.startswith('='):
                return i
        i += 1
    return None


def has_annotation_open(line):
    """True if this line opens a uniform annotation block (contains '<' outside
    a string literal)."""
    in_string = False
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if ch == '\\' and in_string:
            i += 2
            continue
        if ch == '"':
            in_string = not in_string
        elif ch == '<' and not in_string:
            return True
        i += 1
    return False


def uniform_decl_end(lines, start):
    """Given a uniform declaration starts at lines[start], return the index of
    the line that closes the declaration (the line containing the closing '>'
    of the annotation block, typically followed by '= value;').

    ReShade FX uniform declarations look like:
        uniform <type> <name> < ...annotations... > = <value>;
    or single-line:
        uniform <type> <name> < ...; > = <value>;
    or without annotation:
        uniform <type> <name> = <value>;
    or hidden:
        uniform <type> <name> < source = "..."; hidden = true; >;
    """
    line = lines[start]
    # If no annotation block opens on this line, it's a simple declaration.
    if not has_annotation_open(line):
        return start
    # If the annotation opens AND closes on the same line, it's single-line.
    if find_annotation_close(line) is not None and line.rstrip().endswith(';'):
        return start
    # Multi-line: find the line that closes the annotation block.
    for j in range(start + 1, len(lines)):
        if find_annotation_close(lines[j]) is not None:
            # Found the closing '>'. The '= value;' may be on the same line
            # or the next. Find the next line ending with ';'.
            if lines[j].rstrip().endswith(';'):
                return j
            for k in range(j, min(j + 5, len(lines))):
                if lines[k].rstrip().endswith(';'):
                    return k
            return j
    return start


def uniform_category(lines, start):
    """Extract the ui_category from a uniform declaration (possibly multi-line)."""
    end = uniform_decl_end(lines, start)
    for j in range(start, end + 1):
        cat = category_of(lines[j])
        if cat:
            return cat
    return None


def parse_blocks(lines):
    """Parse the file into ordered category blocks.

    Returns:
      pre_lines: lines before the first categorized uniform
      blocks: list of dicts {category, comment_lines[], uniform_lines[]}
      post_lines: lines after the last categorized uniform block
    """
    n = len(lines)
    # Find first categorized uniform (scanning declaration starts).
    first_idx = None
    i = 0
    while i < n:
        if is_uniform_start(lines[i]):
            cat = uniform_category(lines, i)
            if cat:
                first_idx = i
                break
            # Skip past this declaration (it's hidden/uniform without category)
            i = uniform_decl_end(lines, i) + 1
        else:
            i += 1
    if first_idx is None:
        return lines, [], []

    # Find last categorized uniform declaration (scan all).
    last_idx = first_idx
    last_end = uniform_decl_end(lines, first_idx)
    i = last_end + 1
    while i < n:
        if is_uniform_start(lines[i]):
            cat = uniform_category(lines, i)
            end = uniform_decl_end(lines, i)
            if cat:
                last_idx = i
                last_end = end
            i = end + 1
        else:
            i += 1

    # pre_lines = everything before the comment header of the first block.
    # Walk back from first_idx through comment/blank lines.
    pre_end = first_idx
    while pre_end > 0 and is_comment_or_blank(lines[pre_end - 1]):
        pre_end -= 1
    pre_lines = lines[:pre_end]

    # post_lines = everything after the last categorized uniform's declaration.
    # The last block may have trailing hidden uniforms (no ui_category) that
    # belong to it - include those. But comment/blank lines after the last
    # uniform belong to the post-section.
    post_start = last_end + 1
    # Include immediately-adjacent hidden uniforms (no gap) that belong to
    # the last categorized block.
    while post_start < n:
        # Skip blank lines between the last uniform and a possible hidden one.
        scan = post_start
        while scan < n and lines[scan].strip() == '':
            scan += 1
        if scan < n and is_uniform_start(lines[scan]) and uniform_category(lines, scan) is None:
            he = uniform_decl_end(lines, scan)
            # Include the blanks and the hidden uniform.
            post_start = he + 1
        else:
            break
    post_lines = lines[post_start:]

    # Now parse blocks within [pre_end, post_start).
    section = lines[pre_end:post_start]
    sn = len(section)
    blocks = []
    current_cat = None
    current_comment = []
    current_uniforms = []
    i = 0
    while i < sn:
        ln = section[i]
        if is_uniform_start(ln):
            end = uniform_decl_end(section, i)
            decl = section[i:end + 1]
            cat = uniform_category(section, i)
            if cat is None:
                # hidden uniform - attach to current block
                current_uniforms.extend(decl)
                i = end + 1
                continue
            if cat == current_cat:
                current_uniforms.extend(decl)
                i = end + 1
                continue
            # New category: finalize previous block
            if current_cat is not None:
                blocks.append({
                    'category': current_cat,
                    'comment_lines': current_comment,
                    'uniform_lines': current_uniforms,
                })
                current_comment = []
            current_cat = cat
            current_uniforms = list(decl)
            i = end + 1
            continue
        # Comment or blank line: collect the run.
        run_start = i
        while i < sn and is_comment_or_blank(section[i]):
            i += 1
        run = section[run_start:i]
        if i < sn and is_uniform_start(section[i]):
            next_cat = uniform_category(section, i)
            if next_cat is not None and next_cat != current_cat:
                # This run is the header for the next block.
                if current_cat is not None:
                    blocks.append({
                        'category': current_cat,
                        'comment_lines': current_comment,
                        'uniform_lines': current_uniforms,
                    })
                current_cat = None
                current_uniforms = []
                current_comment = run
            else:
                current_uniforms.extend(run)
        else:
            # End of section (no more uniforms) - trailing blanks.
            current_uniforms.extend(run)
    # Finalize last block.
    if current_cat is not None or current_comment:
        blocks.append({
            'category': current_cat,
            'comment_lines': current_comment,
            'uniform_lines': current_uniforms,
        })
    # Move trailing blank lines from the last block to post_lines.
    if blocks:
        last = blocks[-1]
        while last['uniform_lines'] and last['uniform_lines'][-1].strip() == '':
            last['uniform_lines'].pop()
        while post_lines and post_lines[0].strip() == '':
            post_lines.pop(0)
    return pre_lines, blocks, post_lines


def reorder_blocks(blocks):
    """Reorder blocks so the primary (first) stays, and the rest follow
    SHARED_ORDER, with unknown (effect-specific) categories inserted between
    Adaptive Sampling and Blending.

    A comment block containing 'Shared framework systems' (a section-level
    preamble describing the shared-group order) is extracted from its block
    and placed between the primary block and the first shared block, so it
    stays at the head of the shared-groups section regardless of where it
    was originally attached.
    """
    if len(blocks) <= 2:
        return blocks
    # Extract any section-level preamble (multi-category header containing
    # "Shared framework systems"). Scan each block's comment_lines for the
    # contiguous run of comment lines that contains that marker, extract it,
    # and keep the remaining comment lines with the block.
    preamble_lines = []
    for blk in blocks:
        cls = blk['comment_lines']
        if not any('Shared framework systems' in cl for cl in cls):
            continue
        # Find the contiguous comment-block range containing the marker.
        # A comment block is delimited by blank lines (non-comment lines).
        marker_idx = next(i for i, cl in enumerate(cls) if 'Shared framework systems' in cl)
        # Walk back to the start of this comment block (first comment line
        # after a blank or start of list).
        start = marker_idx
        while start > 0 and cls[start - 1].strip().startswith('//'):
            start -= 1
        # Walk forward to the end of this comment block (last comment line
        # before a blank or end of list).
        end = marker_idx
        while end + 1 < len(cls) and cls[end + 1].strip().startswith('//'):
            end += 1
        preamble_lines = cls[start:end + 1]
        blk['comment_lines'] = cls[:start] + cls[end + 1:]
        break
    primary = blocks[0]
    rest = blocks[1:]

    def sort_key(blk):
        cat = blk['category']
        if cat in SHARED_ORDER:
            return SHARED_ORDER.index(cat)
        # Effect-specific -> between Adaptive Sampling (idx 1) and Blending (idx 2)
        return 1.5

    rest_sorted = sorted(rest, key=sort_key)
    result = [primary]
    if preamble_lines:
        # Update the order text in the preamble to match the new order.
        updated = []
        for cl in preamble_lines:
            if 'Order:' in cl:
                cl = cl.replace(
                    'Order: Blending -> Depth Buffer -> Ray Tracing -> Adaptive Sampling -> Chromatic Aberration -> Debanding & Dithering -> Debug.',
                    'Order: Ray Tracing -> Adaptive Sampling -> Blending -> Depth Buffer -> Chromatic Aberration -> Debanding & Dithering -> Debug.'
                )
            updated.append(cl)
        result.append({
            'category': '__preamble__',
            'comment_lines': updated,
            'uniform_lines': [],
        })
    result.extend(rest_sorted)
    return result


def assemble(pre_lines, blocks, post_lines):
    out = list(pre_lines)
    for idx, blk in enumerate(blocks):
        for cl in blk['comment_lines']:
            out.append(cl)
        for ul in blk['uniform_lines']:
            out.append(ul)
        # One blank line separator between blocks
        out.append('\n')
    # Remove trailing blank we just added if post_lines already starts with blank
    while out and out[-1].strip() == '':
        out.pop()
    out.append('\n')
    for pl in post_lines:
        out.append(pl)
    return out


def main():
    if len(sys.argv) < 2:
        print("usage: reorder_groups.py <file.fx> [--dry-run]", file=sys.stderr)
        sys.exit(2)
    dry = '--dry-run' in sys.argv
    path = sys.argv[1]
    with open(path) as f:
        lines = f.readlines()
    pre, blocks, post = parse_blocks(lines)
    print(f"=== {path} ===", file=sys.stderr)
    print(f"  pre: {len(pre)} lines, blocks: {len(blocks)}, post: {len(post)} lines", file=sys.stderr)
    for b in blocks:
        print(f"    [{b['category']}] comment={len(b['comment_lines'])} uniforms={len(b['uniform_lines'])}", file=sys.stderr)
    new_blocks = reorder_blocks(blocks)
    print("  reordered:", file=sys.stderr)
    for b in new_blocks:
        print(f"    [{b['category']}]", file=sys.stderr)
    if dry:
        return
    new_lines = assemble(pre, new_blocks, post)
    with open(path, 'w') as f:
        f.writelines(new_lines)
    print(f"  written {len(new_lines)} lines (was {len(lines)})", file=sys.stderr)


if __name__ == '__main__':
    main()
