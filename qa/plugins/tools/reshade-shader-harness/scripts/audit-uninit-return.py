#!/usr/bin/env python3
"""
audit-uninit-return.py — tree-wide fall-off-end (real X4000) lint.

The d3dcompiler runtime warning X4000 ("use of potentially uninitialized
variable") names a function when that function's control flow can reach the
end without returning a value. d3dcompiler also FALSE-POSITIVES this on
inlined-helper return forms (single ternary returns, if/return+return) —
those cannot be caught statically and are not real defects (the source
returns on all paths; the warning fires on the reshade-fxc-generated HLSL
temp regardless of source form).

This lint catches the one class of X4000 that IS a real, statically-
detectable defect: a non-void function whose body can reach the closing
brace WITHOUT executing a return — i.e. a mode-dispatch / conditional-
return chain with no trailing unconditional return.

It does NOT flag:
  - functions ending in an unconditional `return ...;`
  - functions ending in an `if (cond) return X; return Y;` (final return)
  - functions ending in a multi-line ternary `return cond ?\\n  X\\n  : Y;`
  - functions ending in `if/else` where both branches return (including the
    single-line form `if (c) return X; else return Y;`)
  - void functions

Heuristic (conservative; documented limitations below):
  - Strips line/block comments + preprocessor lines (offset-preserving:
    comments are blanked to spaces so reported line numbers match the raw
    file exactly).
  - Brace-matches each non-void function body.
  - Walks the trailing statements; flags a function iff the last reachable
    statement is a conditional return (`if (...) return ...;` or
    `if (...) { ... return ...; }`) with NO trailing unconditional return
    and NO else branch.

Limitations (documented):
  - Not full path-sensitive flow analysis; complex nested control flow may
    be mis-classified (conservative: leans toward "all-paths-return" to
    avoid false positives, since a false "fall-off-end" finding would block
    CI on correct code).
  - Does not catch d3dcompiler's false-positive X4000 on inlined helpers
    (those are not real defects — see header).
  - Matches the harness contract: --self-test, --group, --except, --json,
    exit codes 0/1/2/3 (per docs/TOOLING-CONVENTIONS.md; 3 = unreadable
    input files, findings still evaluated over the readable set).

Usage:
  python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-uninit-return.py [--root PATH] [--group NAME]
          [--except NAME] [--json] [--self-test]
Exit codes: 0 clean | 1 findings | 2 usage error | 3 unreadable input.
"""
import argparse, json, os, re, sys

# cp1252 Windows consoles cannot encode the em/en dashes this tool prints;
# keep stdout UTF-8-capable (best-effort; a hardened console is not an error).
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass

def default_root():
    # <repo>/qa/plugins/tools/reshade-shader-harness/scripts/<this file> -> <repo>
    return os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))))

VOID_RETURNS = ("void",)

def strip_comments(src):
    """Blank out comments while PRESERVING offsets and line structure:
    every removed character becomes a space, newlines inside block comments
    are kept, so match offsets in the stripped text index the raw file
    exactly (reported line numbers are therefore exact, not heuristic)."""
    out = []
    for line in src.splitlines(keepends=True):
        s = re.sub(r"/\*.*?\*/", lambda m: " " * len(m.group(0)), line)  # one-line block comments
        s = re.sub(r"//[^\n]*", lambda m: " " * len(m.group(0)), s)
        out.append(s)
    text = "".join(out)
    # multi-line /* */ blocks: keep every character's span, newlines included
    text = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)
    return text

def is_preprocessor_or_blank(line):
    s = line.strip()
    return (not s) or s.startswith("#")

def find_functions(src):
    """Yield (name, ret_type, def_start, body_start, body_end) for each def.
    def_start points at the RETURN-TYPE token (not the ^\\s* run, which can
    span newlines in multiline mode), so line numbers are exact."""
    # match: <ret_type> <name>( ... ) {  — at line start (not a call/forward decl)
    pat = re.compile(r"(?m)^\s*(?:static\s+)?(void|int|float|float2|float3|float4|bool|half|double|uint|min16float|min16int)\s+([A-Za-z_]\w*)\s*\([^)]*\)\s*(?::\s*[A-Za-z_]\w*\s*)?\{")
    for m in pat.finditer(src):
        ret = m.group(1)
        name = m.group(2)
        def_start = m.start(1)  # ret-type token offset: line-accurate even after blanked comment lines
        start = m.end()
        depth = 1
        i = start
        n = len(src)
        while i < n and depth > 0:
            if src[i] == '{': depth += 1
            elif src[i] == '}': depth -= 1
            i += 1
        yield name, ret, def_start, start, i - 1

def last_return_reachable(body_lines):
    """Conservative heuristic: return True unless the function's trailing
    statement is a single-line conditional return with no trailing
    unconditional return (the clearest real fall-off-end pattern). Leans
    toward True (all-paths-return) to avoid false positives on correct code
    (a false "fall-off-end" finding would block CI on correct code; the
    d3dcompiler false-positive X4000 on inlined helpers is out of scope)."""
    last = None
    for ln in reversed(body_lines):
        s = ln.strip()
        if not s or s.startswith("#"):
            continue
        last = s
        break
    if last is None:
        return True  # empty body — conservative
    # unconditional return (single or start of multi-line)
    if last.startswith("return"):
        return True
    # multi-line ternary/boolean return continuation
    if last.startswith(":") or last.startswith("?") or last.startswith("&&") or last.startswith("||"):
        return True
    # block close or else clause — conservative all-paths
    if last.startswith("}") or last.startswith("else"):
        return True
    # single-line conditional return with no trailing unconditional return
    # AND no else → the ONLY real fall-off-end pattern this lint catches.
    # A same-line else that itself returns (or begins an else block) is the
    # all-paths form `if (c) return X; else return Y;` — clean.
    if last.startswith("if") and "return" in last:
        if "else" in last:
            tail = last[last.index("else"):]
            if "return" in tail or tail.startswith("else {"):
                return True
        return False
    # anything else — conservative all-paths
    return True

def audit_file(path):
    """Audit one file. Returns (findings, unreadable_count)."""
    findings = []
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            src_raw = fh.read()
    except OSError:
        return findings, 1
    src = strip_comments(src_raw)
    for name, ret, mstart, bstart, bend in find_functions(src):
        if ret in VOID_RETURNS:
            continue
        body = src[bstart:bend]
        body_lines = body.splitlines()
        if last_return_reachable(body_lines):
            continue
        # candidate fall-off-end; exact definition line from the preserved
        # match offset (strip_comments keeps offsets aligned with the raw file)
        line_no = src.count("\n", 0, mstart) + 1
        findings.append((path, line_no, name, ret))
    return findings, 0

def run(root, groups, except_groups=None):
    """Audit the given groups. Returns (findings, unreadable_count)."""
    except_groups = set(except_groups or [])
    findings = []
    unreadable = 0
    shaders = os.path.join(root, "Shaders")
    for group in sorted(groups):
        if group in except_groups:
            continue
        gdir = os.path.join(shaders, group)
        if not os.path.isdir(gdir):
            continue
        for dp, dns, fns in os.walk(gdir):
            dns.sort()  # deterministic walk order independent of the filesystem
            for fn in sorted(fns):
                if fn.endswith((".fx", ".fxh")):
                    f_findings, f_unreadable = audit_file(os.path.join(dp, fn))
                    findings.extend(f_findings)
                    unreadable += f_unreadable
    return findings, unreadable

def rel_path(root, path):
    try:
        return os.path.relpath(path, root).replace(os.sep, "/")
    except ValueError:
        return path.replace(os.sep, "/")

def self_test():
    fixtures = {
        # clean: unconditional trailing return
        "uncond_return": ("float3 f() {\n    if (x) return a;\n    return b;\n}", True),
        # clean: ternary return
        "ternary_return": ("float3 f() {\n    return c ? a : b;\n}", True),
        # clean: multi-line ternary
        "multiline_ternary": ("float3 f() {\n    return (q == 0) ? 0.75\n         : 1.0;\n}", True),
        # clean: if/else both return
        "if_else_return": ("float3 f() {\n    if (c) { return a; }\n    else { return b; }\n}", True),
        # clean: SINGLE-LINE if/else both return (the former false-positive class)
        "single_line_if_else": ("float3 f() {\n    if (c) return a; else return b;\n}", True),
        # clean: mode dispatch with final return (EFX_Blend style)
        "dispatch_final": ("float3 f(int m) {\n    if (m == 1) return a;\n    if (m == 2) return b;\n    return c;\n}", True),
        # FALL-OFF-END: mode dispatch no final return
        "dispatch_no_final": ("float3 f(int m) {\n    if (m == 1) return a;\n    if (m == 2) return b;\n}", False),
        # FALL-OFF-END: single conditional return, no else
        "single_cond": ("float3 f() {\n    if (c) return a;\n}", False),
        # clean: void function (not audited)
        "void_fn": ("void f() {\n    do_something();\n}", True),
        # clean: trailing comment does not shift the reported line
        "comment_before_end": ("float3 f() {\n    if (m == 1) return a;\n    // trailing note\n}", False),
    }
    passed = 0
    for name, (code, expect_clean) in fixtures.items():
        src = strip_comments(code)
        for fn_name, ret, ms, bs, be in find_functions(src):
            if fn_name != "f":
                continue
            body_lines = src[bs:be].splitlines()
            ok = last_return_reachable(body_lines)
            if ok == expect_clean:
                passed += 1
            else:
                print(f"  self-test FAIL: {name}: expected {'clean' if expect_clean else 'fall-off-end'}, got {'clean' if ok else 'fall-off-end'}")
    # line-number fidelity: a fixture whose function sits below a multi-line
    # block comment must report the RAW-file line (offset preservation).
    code_ln = ("/* intro\n   spanning\n   three lines */\nfloat3 f() {\n    if (c) return a;\n}")
    src_ln = strip_comments(code_ln)
    for fn_name, ret, ms, bs, be in find_functions(src_ln):
        if fn_name == "f":
            line = src_ln.count("\n", 0, ms) + 1
            if line == 4:
                passed += 1
            else:
                print(f"  self-test FAIL: comment_line_fidelity: expected line 4, got {line}")
    total = len(fixtures) + 1
    print(f"audit-uninit-return self-test: {passed}/{total} passed")
    return passed == total

def main():
    ap = argparse.ArgumentParser(description="Tree-wide fall-off-end (real X4000) lint")
    ap.add_argument("--root", default=None, help="codebase root (default: derived from this script's location)")
    ap.add_argument("--group", action="append", default=[], help="group(s) to audit (default: all under Shaders/)")
    ap.add_argument("--except", action="append", default=[], help="group(s) to exclude")
    ap.add_argument("--json", action="store_true", help="machine-readable output ({schemaVersion, findings[]}, repo-relative paths)")
    ap.add_argument("--self-test", action="store_true", help="run the self-test suite")
    args = ap.parse_args()
    root = os.path.abspath(args.root) if args.root else default_root()
    if args.self_test:
        ok = self_test()
        return 0 if ok else 1
    shaders_dir = os.path.join(root, "Shaders")
    if not os.path.isdir(shaders_dir):
        print(f"audit-uninit-return: error: Shaders/ not found under {root}", file=sys.stderr)
        return 2
    # default: all top-level groups under Shaders/
    if args.group:
        groups = args.group
    else:
        groups = sorted(d for d in os.listdir(shaders_dir) if os.path.isdir(os.path.join(shaders_dir, d)))
    findings, unreadable = run(root, groups, getattr(args, "except"))
    findings.sort(key=lambda f: (f[0], f[1], f[2]))
    if args.json:
        out = {
            "schemaVersion": 1,
            "tool": "audit-uninit-return",
            "unreadableFiles": unreadable,
            "findings": [
                {"file": rel_path(root, f), "line": l, "function": n, "return_type": r}
                for (f, l, n, r) in findings
            ],
        }
        print(json.dumps(out, indent=2))
    else:
        if unreadable:
            print(f"audit-uninit-return: warning: {unreadable} file(s) could not be read and were skipped", file=sys.stderr)
        if not findings:
            print("audit-uninit-return: clean (0 fall-off-end functions)")
        else:
            print(f"audit-uninit-return: {len(findings)} fall-off-end function(s) (real X4000 candidate):")
            for (f, l, n, r) in findings:
                print(f"  {rel_path(root, f)}:{l}  {r} {n}() - can reach end without returning")
    if unreadable:
        return 3
    return 1 if findings else 0

if __name__ == "__main__":
    sys.exit(main())
