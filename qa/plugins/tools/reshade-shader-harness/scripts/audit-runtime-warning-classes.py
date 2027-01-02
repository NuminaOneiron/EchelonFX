#!/usr/bin/env python3
"""Runtime-warning-class audit: re-identifies the fxc diagnostic classes that
ReShade's runtime D3D compiler emits (X3556 signed integer divide/modulus,
X3557 literal 1-trip loops without [unroll], X4008 literal-zero division,
isnan() candidates) directly in the CURRENT tree, by generating the HLSL that
the vendored ReShade FX compiler (qa/plugins/tools/reshade-shader-harness/tools/bin/reshade-fxc) produces for
every effect and scanning it.

This is the deterministic, offline counterpart of the runtime compile log the
user pasted from ReShade 6.8.0.2155 (MPC-HC): every X3556-class construct it
reports is a signed integer `/`/`%` operation that D3DCompile warns about at
runtime, found here at the generated-HLSL level so it can be fixed and
re-verified without a Windows GPU machine.

The X3570/X3511 class covers the second user-pasted runtime failure batch
(EchelonFX SSGI/SSR/TemporalStabilization, ReShade 6.8.0, D3D): fxc refuses
implicit-derivative instructions (.Sample/tex2D, ddx/ddy/fwidth) inside loops
whose trip count it cannot prove constant (X3570), force-unrolls them, and
fails the whole effect with X3511 when it cannot determine an exact count.
The vendored ReShade FX compiler emits `[fastopt] while` for every dynamic
loop — including constant-bound ones whose body contains a runtime `break`
(the TemporalStabilization case: `for (k = 1; k <= 6)` with `if (k > radius)
break;` compiled to `[fastopt] while (k <= 6)` and still failed) — so any
gradient op inside a loop that is not exactly `[unroll]` with a numeric
literal bound is a runtime compile failure on the D3D backends. The only
documented-safe loop form for gradient ops is therefore `[unroll]` plus a
literal bound; the fix convention is explicit LOD-0 sampling (tex2Dlod on a
single-mip resource is bit-identical to tex2D), which keeps loops dynamic.

Usage (from anywhere):
    qa/plugins/tools/reshade-shader-harness/scripts/audit-runtime-warning-classes.py            # whole tree
    qa/plugins/tools/reshade-shader-harness/scripts/audit-runtime-warning-classes.py <file.fx>  # one effect

Exit code 0 = no findings; 1 = findings (printed as CLASS gen-line: code);
2 = usage error (see the full USAGE text below); a compiler timeout is
reported per file like any other compile failure and still exits 1.

Known blind spots (documented, by design):
  - X3571 (pow with potentially negative base) needs fxc's range analysis;
    this script only lists `pow(` candidates with `isnan()` candidates.
    Fix convention: wrap the base in abs() — bit-identical on the valid
    (non-negative) domain since pow(negative, e) is NaN in HLSL.
  - X3578/X4000 (output/variable not completely initialized) need path
    analysis; review the flagged entry points manually.
  - Operand signedness is recovered from declarations, parameters and casts;
    array element types are not tracked (float-array element math may be
    reported as a candidate — check the element type before fixing).
  - X3511's second clause ("unrolled loop is too large") is not modeled: an
    [unroll] literal-bound loop whose unrolled body exceeds fxc's instruction
    budget would still fail at runtime. Largest [unroll] body in the tree is
    bounded (8x8 blocks), so this is accepted as residual risk.
  - `[unroll]` + literal bound predicates any runtime `break`/`continue` (the
    break becomes `if (!cond) { ...body... }`) and fully unrolls the literal
    trip count, so gradient ops inside are legal (modeled as SAFE: 0 findings).
    An earlier version of this note misattributed the EchelonFX_AdaptiveLens
    Ghosting X3511 runtime failure (440 iterations) to the break; that was the
    X3511 "unrolled loop is too large" clause already documented above (the
    9-iteration literal bound was honored, but the inlined body exceeded fxc's
    instruction budget), NOT a break-predication failure. When the vendored
    compiler converts `[unroll]`+break to `[fastopt]` (dropping the attribute),
    the loop is classified `dynamic` and already flagged by the dynamic clause.
    The Ghosting loop has since been rewritten with a POSITIVE tail-guard
    `if (i <= count) { ...body... }` for clarity, though the original
    [unroll]+break form was also safe.
  - `do { } while` is not emitted by the vendored compiler and is not modeled.

Usage: `--self-test` runs the embedded deterministic assertions (no fxc and
no shader tree needed); otherwise every argument is an .fx path, defaulting
to the whole Shaders tree. Exit code 0 = no BLOCKING findings; 1 = blocking
findings. Classes X3556, X3557, X4008 and X3570/X3511 are blocking (they
reproduce diagnostics that appear in the user's runtime compile log). The
`isnan-candidate` listing is informational by deliberate disposition: every
site in the tree is a hand-written NaN/Inf guard (ZenteonFX ZenteonCommon.fxh
VecToCol, MaxG3D HDRShadersFunctions.fxh IsNAN, Fubax PerfectPerspective
vignette guard), fxc's exact folding behavior for `x != x` comparisons
cannot be verified in this sandbox, and no replacement (e.g. bit-pattern
checks) can be proven output-identical here. Candidates are printed for
review but do not fail the gate; recorded in docs/LIMITATIONS.md.
"""
import os, platform, re, subprocess, sys
from typing import NoReturn

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))))
SHADERS = os.path.join(ROOT, "Shaders")


def _platform_id(current_platform: str) -> str:
    """The harness per-platform tool directory name (e.g. linux-x64, win32-x64)."""
    machine = platform.machine().lower()
    arch = {"x86_64": "x64", "amd64": "x64", "aarch64": "arm64"}.get(machine, machine)
    os_name = "win32" if current_platform == "nt" else ("darwin" if sys.platform == "darwin" else "linux")
    return f"{os_name}-{arch}"


def compiler_path(root: str, platform_name: str | None = None) -> str:
    """Resolve the platform-specific ReShade compiler.

    Mirrors the harness resolver: the HARNESS_FXC override, then the gitignored
    per-platform directory (tools/bin/<platform>-<arch>/, where the harness and
    the setup scripts stage fresh builds), then the tracked tools/bin copy. The
    Windows build emits reshade-fxc.exe, so a checked-in Linux ELF with the
    extensionless name is never passed to CreateProcess. The first candidate
    that exists and is executable wins; the tracked copy is the fallback so a
    missing binary still yields a path the self-healing build can write.
    """
    current_platform = platform_name or os.name
    executable = "reshade-fxc.exe" if current_platform == "nt" else "reshade-fxc"
    bin_dir = os.path.join(root, "qa", "plugins", "tools", "reshade-shader-harness", "tools", "bin")
    override = os.environ.get("HARNESS_FXC")
    if override and os.path.isfile(override):
        return override
    staged = os.path.join(bin_dir, _platform_id(current_platform), executable)
    tracked = os.path.join(bin_dir, executable)
    if os.path.isfile(staged) and os.access(staged, os.X_OK):
        return staged
    return tracked


FXC = compiler_path(ROOT)


def ensure_compiler() -> "NoReturn | None":
    """Build the vendored compiler once when the resolved path cannot run.

    A POSIX checkout can carry the tracked binary without its executable bit.
    The native build script (the same one scripts/setup.sh runs) produces a
    runnable binary at that path; without a C++20 compiler the audit stops with
    an actionable message instead of a PermissionError traceback.
    """
    global FXC
    if os.access(FXC, os.X_OK):
        return None
    if os.name == "nt":
        sys.exit(f"error: the ReShade FX compiler is missing or not runnable at {FXC}. Run qa/plugins/tools/reshade-shader-harness/tools/native/reshade-fxc/build.ps1 first.")
    build = os.path.join(ROOT, "qa", "plugins", "tools", "reshade-shader-harness", "tools", "native", "reshade-fxc", "build.sh")
    print(f"note: {FXC} is not executable; building it with {build}")
    built = subprocess.run(["bash", build], capture_output=True, text=True)
    if built.returncode != 0 or not os.access(FXC, os.X_OK):
        sys.exit(f"error: could not build the ReShade FX compiler (a C++20 compiler is required). Build output:\n{built.stdout[-800:]}{built.stderr[-800:]}")
    return None

def _reshade_version_macro():
    """Derive the --reshade-version macro (e.g. 60800 for 6.8.0) from the
    vendored compiler's version.h, so an update-deps bump cannot silently
    leave this audit compiling against a stale reported version."""
    header = os.path.join(ROOT, "qa", "plugins", "tools", "reshade-shader-harness", "tools", "native", "reshade-fxc", "version.h")
    try:
        text = open(header, encoding="utf-8").read()
        major = re.search(r"#define\s+VERSION_MAJOR\s+(\d+)", text)
        minor = re.search(r"#define\s+VERSION_MINOR\s+(\d+)", text)
        if major and minor:
            return int(major.group(1)) * 10000 + int(minor.group(1)) * 100
    except OSError:
        pass
    return 60800  # the documented fallback (ReShade 6.8.0)

RESHADE_VERSION = str(_reshade_version_macro())

TOK = re.compile(r"(_\d+|\d+\.\d*(?:[eE][+-]?\d+)?|\.\d+(?:[eE][+-]?\d+)?|\d+\.?(?:[eE][+-]?\d+)?[uU]?|\w+)")
DECL = re.compile(r"^\s*(?:(?:uniform|static|const|global|inline|row_major|column_major|precise)\s+)*(?:const\s+)?"
                  r"(bool2?|bool3?|bool4?|int1?|int2|int3|int4|uint1?|uint2|uint3|uint4|half1?|half2|half3|half4|"
                  r"float1?|float2|float3|float4|min16int\d?|min16uint\d?|int64_t|double)\s+(_\d+|\w+)"
                  r"(?:\s*\[\s*\w*\s*\])?\s*(=|;|,)")
PARAM = re.compile(r"\b(?:in|out|inout)?\s*(bool2?|bool3?|bool4?|int1?|int2|int3|int4|uint1?|uint2|uint3|uint4|"
                   r"half1?|half2|half3|half4|float1?|float2|float3|float4|min16int\d?|min16uint\d?)\s+"
                   r"(_\d+|\w+)(?:\s*\[\d*\])?\s*(?:,|\)|$)")
UINT = {"uint","uint1","uint2","uint3","uint4","min16uint","min16uint2","min16uint3","min16uint4"}
INTT = {"int","int1","int2","int3","int4","min16int","min16int2","min16int3","min16int4","int64_t"}
CAST_TAIL = re.compile(r"\(\s*(u?int\d*|float\d*|half\d*|double)\s*\)\s*(?:\(\s*)?(?:\(\s*\w+\d*\s*\)\s*)?"
                       r"[\w.]+(?:\s*\)\.?\w*)?\s*$")
# X3570/X3511: implicit-derivative operations in generated HLSL. `.Sample(`
# and `.SampleBias(` carry implicit gradients; ddx/ddy (incl. _coarse/_fine)
# and fwidth are explicit gradient ops. Explicit-LOD/explicit-gradient forms
# (.SampleLevel, .SampleGrad, .Load, .Gather*) are gradient-safe.
GRAD = re.compile(r"\.(?:Sample|SampleBias)\s*\(|\bddx(?:_coarse|_fine)?\s*\(|"
                  r"\dddy(?:_coarse|_fine)?\s*\(|\bfwidth\s*\(")
# Loop openers as emitted by the vendored compiler: optional attributes then
# while/for with a parenthesized header. Greedy to the last ')' on the line.
LOOP = re.compile(r"((?:\[\w+(?:\(\s*\d+\s*\))?\]\s*)*)(while|for)\s*\((.*)\)")
# float-family type constructor at the start of an operand expression
FLOAT_CTOR = re.compile(r"(?:float|half|double|bool)\d*\s*\(")

def target_include_dirs(fx):
    """Per-file include path, mirroring the harness sandbox semantics.

    Grouped effects compile against their OWN group subtree plus the Shaders
    root (ReShade.fxh and friends). The former single tree-wide dir list made
    same-named headers from different groups (e.g. BFBFX/ZenteonCommon.fxh vs
    ZenteonFX/ZenteonCommon.fxh) all resolve at once, declaring every shared
    helper twice and failing with X3067 ambiguous-call errors that no real
    ReShade session ever sees (ReShade resolves includes relative to the
    includer). Files directly at the Shaders root keep the tree-wide path
    (they are the cross-group library entry points).
    """
    rel = os.path.relpath(fx, SHADERS)
    if os.sep not in rel and "/" not in rel:
        return collect_dirs(SHADERS)
    group_dir = os.path.join(SHADERS, rel.split(os.sep)[0].replace("/", os.sep))
    return [SHADERS] + collect_dirs(group_dir)


def collect_dirs(base):
    dirs = [base]
    def visit(d):
        try:
            entries = os.listdir(d)
        except OSError:
            return
        for e in entries:
            full = os.path.join(d, e)
            if os.path.isdir(full):
                dirs.append(full)
                visit(full)
    visit(base)
    return dirs

def signedness(tok, types, left_text):
    if left_text is not None:
        m = CAST_TAIL.search(left_text.rstrip())
        if m:
            c = m.group(1)
            return "uint" if c.startswith("uint") else ("int" if c.startswith("int") else "float")
    if tok is None:
        return "none"
    if re.fullmatch(r"\d+[uU]", tok):
        return "uint"
    if re.fullmatch(r"\d+", tok):
        return "int"
    if re.fullmatch(r"(\d+\.\d*|\.\d+|\d+\.?\d*(?:[eE][+-]?\d+)?)", tok):
        return "float"
    t = types.get(tok)
    if t in UINT: return "uint"
    if t in INTT: return "int"
    if t: return "other"
    return "unknown"

def scan(lines):
    findings = []
    types = {}
    for line in lines:
        code = line.split("//")[0]
        m = DECL.match(code)
        if m:
            types[m.group(2)] = m.group(1)
            continue
        for pm in PARAM.finditer(code):
            types[pm.group(2)] = pm.group(1)
    for ln, line in enumerate(lines, 1):
        code = line.split("//")[0]
        m = DECL.match(code)
        if m:
            types[m.group(2)] = m.group(1)
        if "/" in code or "%" in code:
            for opm in re.finditer(r"(?<![/*])(/|%)(?![/*=])", code):
                left, right = code[:opm.start()], code[opm.end():]
                lt = TOK.findall(left); rt = TOK.findall(right)
                ls = signedness(lt[-1] if lt else None, types, left)
                rs = signedness(rt[0] if rt else None, types, None)
                # A float-family type constructor or cast on either operand
                # promotes the whole operation to float math (X3556 is for
                # signed-integer/signed-integer only): `x / float3(...)` and
                # `x / (float)y` are float divisions, not integer ones.
                rstrip_l = right.lstrip()
                if (FLOAT_CTOR.match(rstrip_l)
                        or re.match(r"\(\s*(?:float|half|double|bool)\d*\s*\)", rstrip_l)):
                    rs = "float"
                if "uint" in (ls, rs) or "float" in (ls, rs) or "other" in (ls, rs):
                    continue
                if "int" in (ls, rs):
                    findings.append(("X3556", ln, code.strip()[:110]))
        for m in re.finditer(r"\bisnan\s*\(", code):
            findings.append(("isnan-candidate", ln, code.strip()[:110]))
        for m in re.finditer(r"/\s*0\.0*e?\+?0*\b", code):
            findings.append(("X4008", ln, code.strip()[:110]))
        mm = re.search(r"for\s*\(([^;]*);([^;]*);([^)]*)\)", code)
        if mm and (re.search(r"<\s*1\b", mm.group(2)) or re.search(r"<=\s*0\b", mm.group(2))) and "[unroll]" not in code:
            findings.append(("X3557", ln, code.strip()[:110]))
    return findings

LIT_BOUND = re.compile(r"[<>]=?\s*\d+[uU]?(?![.\w])")
UNROLL_ATTR = re.compile(r"\[unroll(?:\(\s*(\d+)\s*\))?\]")

def loop_is_gradient_safe(attrs, cond):
    """Classify a generated loop header for gradient-instruction legality:
      'unroll'     — [unroll] (+ literal bound, or explicit unroll(n) count):
                     fxc fully unrolls and predicates breaks; gradient ops legal.
      'unrollable' — integer-literal bound without [unroll]: fxc derives the
                     exact trip count and unrolls, BUT a runtime `break`
                     defeats its trip-count analysis and triggers the X3511
                     unroll failure (proven by the TemporalStabilization
                     runtime log: [fastopt] while (k <= 6) + break + Sample).
      'dynamic'    — identifier/float bound or non-literal [unroll]: fxc cannot
                     prove termination; gradient ops force-unroll and fail."""
    m = UNROLL_ATTR.search(attrs)
    if m:
        if m.group(1) is not None or LIT_BOUND.search(cond):
            return "unroll"
        return "dynamic"
    if LIT_BOUND.search(cond):
        return "unrollable"
    return "dynamic"

def scan_gradient_loops(lines):
    """X3570/X3511 class: report gradient ops that execute inside a loop where
    fxc cannot prove a constant trip count: dynamic bounds always, and
    unroll-less literal bounds whose body contains a break. A break is
    attributed to the innermost enclosing loop only. [unroll]-literal loops
    are always safe; unroll-less literal loops are safe while break-free.
    Simple local `int NAME = <literal>;` bindings that are never reassigned
    are folded like fxc's constant propagation does (e.g. BoxBlur's
    `int samples = 3;`), so identifier bounds through them count as literal."""
    decl_re = re.compile(r"\s*int\s+(\w+)\s*=\s*(\d+)\s*;")
    assign_re = re.compile(r"\b(\w+)\s*(?:\+\+|--|\+=|-=|\*=|/=|%=|=(?!=))|(?:\+\+|--)\s*(\w+)")
    declared = {}
    for line in lines:
        dm = decl_re.match(line.split("//")[0])
        if dm:
            declared[dm.group(1)] = dm.group(2)
    assigned = set()
    for line in lines:
        code = line.split("//")[0]
        dm = decl_re.match(code)
        body = code[dm.end():] if dm else code
        for am in assign_re.finditer(body):
            assigned.add(am.group(1) or am.group(2))
    consts = {k: v for k, v in declared.items() if k not in assigned}
    findings = []
    depth = 0
    frames = []  # [cls, header, open_depth, opened, has_break]
    for ln, line in enumerate(lines, 1):
        code = line.split("//")[0]
        if not code.lstrip().startswith("}"):  # `} while (..)` do-while closer
            lm = LOOP.search(code)
            if lm:
                cond = lm.group(3)
                for name, value in consts.items():
                    cond = re.sub(r"\b%s\b" % re.escape(name), value, cond)
                cls = loop_is_gradient_safe(lm.group(1), cond)
                frames.append([cls, lm.group(0), depth, "{" in code, False])
        if frames and re.search(r"\bbreak\b", code):
            frames[-1][4] = True
        gm = GRAD.search(code)
        if gm and frames:
            unsafe = [f for f in frames
                      if f[0] == "dynamic" or (f[0] == "unrollable" and f[4])]
            if unsafe:
                findings.append(("X3570/X3511", ln,
                                 "%s inside %s" % (gm.group(0), unsafe[-1][1].strip()[:90])))
        depth += code.count("{") - code.count("}")
        for f in frames:
            if depth > f[2]:
                f[3] = True
        while frames and frames[-1][3] and frames[-1][2] >= depth:
            frames.pop()
    return findings

def self_test():
    # The Windows and POSIX build scripts intentionally use different binary
    # names; verify both paths so the Windows audit cannot execute the Linux
    # ELF compiler which is tracked beside the Windows .exe.
    path_failures = 0
    path_cases = (
        ("nt", "reshade-fxc.exe"),
        ("posix", "reshade-fxc"),
    )
    for platform_name, expected_name in path_cases:
        actual = compiler_path(".", platform_name)
        ok = actual.endswith(expected_name)
        print("  [%s] compiler path for %s -> %s"
              % ("ok" if ok else "FAIL", platform_name, actual))
        if not ok:
            path_failures += 1

    # X3556 is specifically signed-integer / or %. Keep this separate
    # from the gradient-loop suite so numeric promotions are regression-tested.
    division_cases = (
        (1, "signed integer division is blocking",
         ["int numerator = 96;", "int denominator = 12;",
          "int quotient = numerator / denominator;"]),
        (1, "signed integer remainder is blocking",
         ["int numerator = 97;", "int denominator = 12;",
          "int remainder = numerator % denominator;"]),
        (0, "explicit float-domain division is not X3556",
         ["int numerator = 96;", "int denominator = 12;",
          "int quotient = (int)((float)numerator / (float)denominator);"]),
        (0, "unsigned integer division is not signed X3556",
         ["uint numerator = 96u;", "uint denominator = 12u;",
          "uint quotient = numerator / denominator;"]),
    )
    division_failures = 0
    for expected, desc, lines in division_cases:
        got = sum(1 for cls, _line, _code in scan(lines) if cls == "X3556")
        status = "ok" if got == expected else "FAIL"
        if got != expected:
            division_failures += 1
        print("  [%s] %s -> %d finding(s)"
              % (status, desc, got))

    S = "S"
    cases = [
        (0, "fastopt literal 25, break-free + Sample (SHADERDECK shape: fxc "
            "derives the count, unrolls, compiles with only X3570 warning)",
         ["[fastopt] while (i_830 < 25)", "{",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (0, "plain while literal, no attribute, break-free + Sample",
         ["while (i < 18)", "{",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (0, "unroll + u-suffix literal (Fubax shape)",
         ["[unroll] while (s_470 < 4u)", "{",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (0, "unroll(n) explicit count + dynamic condition",
         ["[unroll(8)] while (s < maxIter_1)", "{",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (1, "unroll + float bound (AdaptiveFog shape: uncountable)",
         ["[unroll] while (BloomSample.x > -2.00000000e+00)", "{",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (0, "unroll literal + runtime break + Sample (predicated unroll, accepted)",
         ["[unroll] while (i < 6)", "{",
          "\tif (k > radius_9)", "\t\tbreak;",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (1, "break attributed to innermost loop only: dynamic outer + "
            "unrollable inner with break",
         ["[fastopt] while (j < n_3)", "{",
          "\twhile (i < 4)", "\t{",
          "\t\tif (done_1)", "\t\t\tbreak;",
          "\t\tfloat4 x = %s.Sample(uv);" % S, "\t}", "}"]),
        (1, "identifier bound plain while (NiceGuy Rim shape)",
         ["while (i <= V__BLUR_ITERATION_)", "{",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (0, "local int literal binding folded like fxc const-prop (BoxBlur shape)",
         ["int samples = 3;", "[fastopt] while (y_728 <= samples)", "{",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (1, "local int bound from a runtime value is not folded",
         ["int width = size_1;", "while (i <= width)", "{",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (1, "local int binding invalidated by later reassignment",
         ["int samples = 3;", "samples = count_2;", "while (i <= samples)", "{",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (1, "folding the induction variable cannot make an identifier bound "
            "countable (the other operand stays unknown)",
         ["int i = 0;", "[fastopt] while (i < count_1)", "{",
          "\ti = i + 1;",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (1, "float bound plain while (HDRMotionBlur shape)",
         ["while (s_2574 <= 1.00000000e+00)", "{",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (1, "fastopt while + Sample (SSGI runtime failure shape)",
         ["[fastopt] while (i < count_608)", "{",
          "\tfloat4 x = %s.Sample(uv);" % S, "}"]),
        (1, "unroll with identifier bound + Sample (cannot prove count)",
         ["[unroll] while (i < maxIter_2)", "{",
          "\tfloat4 x = %s.Sample(uv);" % S, "}"]),
        (0, "unroll literal bound + Sample (safe unrolled form)",
         ["[unroll] while (refineIndex < 4)", "{",
          "\tfloat4 x = %s.Sample(uv);" % S, "}"]),
        (0, "SampleLevel inside dynamic loop (the applied fix convention)",
         ["[fastopt] while (i < count_608)", "{",
          "\tfloat4 x = %s.SampleLevel(S.s, uv, 0);" % S, "}"]),
        (0, "gradient op outside any loop",
         ["\tfloat4 x = %s.Sample(uv);" % S]),
        (1, "constant literal bound via [fastopt] with runtime break + Sample "
            "(TemporalStabilization runtime failure shape)",
         ["[fastopt] while (k <= 6)", "{",
          "\tif (k > radius_9)", "\t\tbreak;",
          "\tfloat3 c = %s.Sample(S.s, uv).rgb;" % S, "}"]),
        (0, "constant literal bound via [fastopt], SampleLevel, runtime break",
         ["[fastopt] while (k <= 6)", "{",
          "\tif (k > radius_9)", "\t\tbreak;",
          "\tfloat3 c = %s.SampleLevel(S.s, uv, 0).rgb;" % S, "}"]),
        (1, "safe [unroll] literal loop nested inside dynamic loop",
         ["[fastopt] while (j < n_3)", "{",
          "\t[unroll] while (i < 4)", "\t{",
          "\t\tfloat4 x = %s.Sample(uv);" % S, "\t}", "}"]),
        (1, "ddx inside dynamic loop",
         ["[fastopt] while (i < count_1)", "{",
          "\tfloat g = ddx(uv.x);", "}"]),
        (0, "ddx inside unroll literal loop",
         ["[unroll] while (i < 8)", "{", "\tfloat g = ddx(uv.x);", "}"]),
        (1, "fwidth inside dynamic loop",
         ["[fastopt] while (i < n_2)", "{", "\tfloat g = fwidth(uv.x);", "}"]),
        (1, "SampleBias inside dynamic loop",
         ["[fastopt] while (i < n_2)", "{",
          "\tfloat4 x = %s.SampleBias(S.s, uv, 0.5);" % S, "}"]),
        (0, "frame does not leak across functions",
         ["float4 A() {", "[fastopt] while (i < n_1)", "{",
          "\tfloat4 x = %s.SampleLevel(S.s, uv, 0);" % S, "}", "return x; }",
          "float4 B() {", "\treturn %s.SampleLevel(S.s, uv, 0);" % S, "}"]),
        (0, "single-line loop without gradient",
         ["[fastopt] while (i < n_1) { acc += 1.0; }"]),
        (1, "single-line dynamic loop with gradient",
         ["[fastopt] while (i < n_1) { acc += %s.Sample(uv).r; }" % S]),
        (0, "Sample(.Level prefix) is not flagged as Sample",
         ["[fastopt] while (i < n_1)", "{",
          "\tfloat4 x = %s.SampleLevel(S.s, uv, 0);" % S, "}"]),
        (0, "commented-out gradient ignored",
         ["[fastopt] while (i < n_1)", "{",
          "\t// float4 x = %s.Sample(uv);" % S, "}"]),
        (0, "do-while closer line not treated as loop opener",
         ["do", "{", "\tacc += 1.0;", "} while (i < n_1);"])
    ]
    gradient_failures = 0
    for expected, desc, lines in cases:
        got = len(scan_gradient_loops(lines))
        status = "ok" if got == expected else "FAIL"
        if got != expected:
            gradient_failures += 1
        print("  [%s] %s -> %d finding(s)" % (status, desc, got))
    failures = path_failures + division_failures + gradient_failures
    print("integer-division self-test: %d/%d cases pass"
          % (len(division_cases) - division_failures, len(division_cases)))
    print("gradient-loop self-test: %d/%d cases pass"
          % (len(cases) - gradient_failures, len(cases)))
    return 1 if failures else 0

USAGE = """usage: audit-runtime-warning-classes.py [--self-test] | [--help] | [<file.fx> ...]

With no arguments the whole Shaders tree is scanned. Each argument must be an
existing .fx file (directories are not compiled individually; run the default
whole-tree scan instead). Exit codes: 0 = no blocking findings,
1 = blocking findings, 2 = usage error. This matches the argparse-based
helper scripts (echelonfx_validate.py and friends), which also exit 2 on
unrecognized arguments."""


def fail_usage(message: str) -> "NoReturn":
    print(f"error: {message}", file=sys.stderr)
    print(USAGE, file=sys.stderr)
    sys.exit(2)


def main():
    args = sys.argv[1:]
    if "--help" in args or "-h" in args:
        print(USAGE)
        sys.exit(0)
    ensure_compiler()
    if "--self-test" in args:
        if len(args) != 1:
            fail_usage("--self-test must be the only argument")
        sys.exit(self_test())
    for arg in args:
        if arg.startswith("-"):
            fail_usage(f"unrecognized option {arg!r}")
        if not arg.lower().endswith(".fx"):
            fail_usage(f"argument {arg!r} is not an .fx file path")
        if not os.path.isfile(arg):
            fail_usage(f".fx file not found: {arg}")
    targets = list(dict.fromkeys(os.path.abspath(a) for a in args))
    # Absolute paths are REQUIRED: the vendored compiler resolves quote
    # includes differently for a relative effect path (a same-named header
    # can then enter through the -I search and defeat #pragma once, e.g.
    # BFBFX ZenWork's RES macro redefinition), producing failures no real
    # ReShade session sees. os.walk targets are already absolute.
    if not targets:
        for dp, _, fs in os.walk(SHADERS):
            targets.extend(os.path.join(dp, f) for f in fs if f.lower().endswith(".fx"))
        targets.sort()
    outdir = os.path.join(ROOT, "qa", "plugins", "tools", "reshade-shader-harness", "artifacts", "runtime-warning-audit")
    os.makedirs(outdir, exist_ok=True)
    bad = 0
    for fx in targets:
        rel = os.path.relpath(fx, SHADERS)
        out = os.path.join(outdir, rel.replace(os.sep, "__") + ".hlsl")
        args = [FXC, "--hlsl", "--reshade-version", RESHADE_VERSION, "-Fo", out]
        for d in target_include_dirs(fx):
            args += ["-I", d]
        args.append(fx)
        try:
            r = subprocess.run(args, capture_output=True, text=True, timeout=180)
        except subprocess.TimeoutExpired:
            # A hung vendored-compiler invocation is a per-file finding, not a
            # crash: report it like any other compile failure and keep the
            # sweep deterministic (no raw traceback, same exit contract).
            print(f"{rel}: COMPILE FAILED (timeout after 180s)")
            bad = 1
            continue
        if r.returncode != 0:
            # Surface the compiler's own reason (first error lines): a bare
            # "COMPILE FAILED" gave no actionable signal when a per-file
            # failure appeared in the sweep.
            reason = (r.stderr or "").strip().splitlines()
            # A Windows-backslash include path (e.g. '.\MartysMods\mmx_global.fxh')
            # cannot resolve on Linux/macOS: the vendored compiler treats '\' as
            # a literal character, not a path separator, so the preprocessor
            # reports "could not open included file" for every such include.
            # Third-party packages that ship Windows-only include paths (iMMERSE
            # MartysMods) are a portability limitation of this Linux sandbox,
            # not a shader defect or a runtime warning class — skip them
            # without failing the gate (the EchelonFX tree, which is the audit's
            # primary subject, uses portable forward-slash includes throughout).
            # Downstream notices that cascade from the unopened includes (e.g.
            # a DX9-wrapper check that only fires once the include chain parsed)
            # are also covered, since every include failure is a Windows path.
            inc_failures = [l for l in reason if "could not open included file" in l]
            win_inc = [l for l in inc_failures if "\\" in l]
            if inc_failures and len(win_inc) == len(inc_failures):
                print(f"{rel}: SKIPPED (Windows include path — portability limitation)")
                continue
            print(f"{rel}: COMPILE FAILED")
            for line in reason[:3]:
                print(f"  {line}")
            bad = 1
            continue
        lines = open(out, encoding="utf-8", errors="replace").read().splitlines()
        f = scan(lines) + scan_gradient_loops(lines)
        blocking = [x for x in f if not x[0].startswith("isnan")]
        info = [x for x in f if x[0].startswith("isnan")]
        if info:
            print(f"{rel}: {len(info)} informational candidate(s)")
            for cls, ln, code in info:
                print(f"  {cls}@gen({ln}): {code}")
        if blocking:
            bad = 1
            print(f"{rel}: {len(blocking)} blocking finding(s)")
            for cls, ln, code in blocking:
                print(f"  {cls}@gen({ln}): {code}")
    sys.exit(bad)

if __name__ == "__main__":
    main()
