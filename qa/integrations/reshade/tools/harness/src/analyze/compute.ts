/**
 * Compute-pipeline static analysis: group sync hazards, atomic contention,
 * and groupshared (LDS) footprint over a preprocessed translation unit.
 *
 * Grounding (research/hlsl-gpu-performance-research.md, clusters B1/C1/C4):
 *  - C4 / Sync: "The behavior of calls to this function that are within
 *    diverging branches of a thread group are undefined"
 *    (GroupMemoryBarrierWithGroupSync, MS Learn). ReShade FX `barrier()` maps
 *    exactly to GroupMemoryBarrierWithGroupSync (vendored compiler,
 *    effect_symbol_table_intrinsics.inl). A barrier inside a loop body is
 *    flagged because loop trip counts are per-thread unless provably
 *    group-uniform; loops with group-uniform trip counts are legal, so the
 *    rule is advisory (warning), not a gate failure. Barriers guarded by a
 *    plain `if` are NOT flagged: branch uniformity is not statically decidable
 *    without the compiler's uniformity analysis, and flagging every guarded
 *    barrier would drown real signals in false positives.
 *  - C1 / Atomics: global atomic read-modify-write serializes per address
 *    (~1 op per L2 clock). An atomic inside a loop means per-iteration
 *    contention; the standard fix is a per-thread register accumulator plus a
 *    single aggregation outside the loop. Advisory (warning) because some
 *    loops legitimately need per-iteration atomics (e.g. iterated list pops).
 *    Atomics whose first argument is a groupshared variable declared in this
 *    unit get an LDS-specific message instead (on-chip, no L2 round-trip, but
 *    still per-address serialization within the group).
 *  - B1 / LDS: `groupshared` lives in on-chip SRAM (D3D12/HLSL hard cap
 *    32 KB per group); every KB reduces resident groups, i.e. occupancy.
 *    Reported as info with computed byte totals where types and dimensions
 *    are statically known. Min-precision types are sized at 32 bits per
 *    component: the pinned compiler has no 16-bit codegen path (research
 *    misconception #2) and D3D12 TGSM is addressed in 32-bit units, so
 *    min16float = 4 B, min16float2 = 8 B, min16float4 = 16 B.
 *
 * Loop-body extraction covers `for`/`while` (via the shared loopSpans helper)
 * AND `do ... while (...);` (scanned here directly, because loopSpans only
 * associates the trailing `while (...)` condition span with a do-loop, which
 * would miss calls in the do-body). Braced (`do { ... } while`) and braceless
 * (`do stmt; while`) forms are both handled: the vendored parser accepts any
 * single statement as a do-body (effect_parser_stmt.cpp -> parse_statement).
 * The do-keyword walk skips string literals and comments so a "do" inside
 * them can never open a phantom span. Comma-separated declarators are not
 * accepted by the vendored declaration parser, so single-declarator
 * groupshared scanning covers every legal declaration. All rules are
 * deterministic: positions come from loop-span + string-aware token scans of
 * compute-reachable function bodies; nothing fires on pixel/vertex-only code.
 */
import type { Finding, FxModule } from '../types.ts';
import { lineOf, lineStartsOf, type LineMapper } from '../fxlang.ts';
import { loopSpans, matchBrace, scanCode, type LexicalIndex } from './shared.ts';

export interface ComputeInput {
  preprocessed: string;
  module: FxModule;
  mapper: LineMapper;
  unitName: string;
  /** Shared line index from the analyzer registry, when available. */
  lineStarts?: number[];
  lexicalIndex?: LexicalIndex;
}

/** Group-sync intrinsics exposed by the vendored ReShade FX compiler. */
export const BARRIER_INTRINSICS = new Set(['barrier', 'groupMemoryBarrier', 'memoryBarrier']);

/** Atomic read-modify-write intrinsics exposed by the vendored compiler. */
export const ATOMIC_INTRINSICS = new Set([
  'atomicAdd', 'atomicAnd', 'atomicCompareExchange', 'atomicExchange',
  'atomicMax', 'atomicMin', 'atomicOr', 'atomicXor',
]);

/**
 * Byte sizes for groupshared element types (D3D12 scalar/vector layout).
 * Min-precision types are 32-bit components: the pinned compiler has no
 * 16-bit codegen (research misconception #2) and D3D12 TGSM is addressed in
 * 32-bit units, so min16float = 4 B, min16float2 = 8 B, min16float4 = 16 B.
 */
const TYPE_BYTES: Record<string, number> = {
  bool: 4, int: 4, uint: 4, dword: 4, float: 4, min16float: 4, min16int: 4, min16uint: 4,
  int2: 8, uint2: 8, float2: 8, min16float2: 8, min16int2: 8, min16uint2: 8,
  int3: 12, uint3: 12, float3: 12, min16float3: 12, min16int3: 12, min16uint3: 12,
  int4: 16, uint4: 16, float4: 16, min16float4: 16, min16int4: 16, min16uint4: 16,
  float4x4: 64, float4x3: 48, float3x4: 48, float3x3: 36, float2x2: 16,
};

/** Function names reachable (transitively) from the given entry points. */
function reachableFrom(entries: Iterable<string>, fnByName: Map<string, { bodyStart: number; bodyEnd: number }>, text: string): Set<string> {
  const seen = new Set<string>();
  const visit = (name: string): void => {
    if (seen.has(name)) return;
    seen.add(name);
    const fn = fnByName.get(name);
    if (!fn) return;
    const body = text.slice(fn.bodyStart, fn.bodyEnd);
    const re = /\b([A-Za-z_][A-Za-z0-9_]*)\s*\(/g;
    let m: RegExpExecArray | null;
    while ((m = re.exec(body)) !== null) {
      if (fnByName.has(m[1])) visit(m[1]);
    }
  };
  for (const e of entries) visit(e);
  return seen;
}

export function analyzeCompute(input: ComputeInput): Finding[] {
  const findings: Finding[] = [];
  const { preprocessed: text, module, mapper } = input;
  const lineStarts = input.lineStarts ?? lineStartsOf(text);

  /** 1-based source line of an absolute offset (binary search over line starts). */
  const lineAt = (pos: number): number => lineOf(lineStarts, pos);

  /** Trimmed snippet of a 1-based source line (no whole-text split). */
  const snippetAt = (line: number): string => {
    const start = lineStarts[line - 1] ?? 0;
    const nl = text.indexOf('\n', start);
    return text.slice(start, nl === -1 ? undefined : nl).trim().slice(0, 200);
  };

  // Compute entry points and the functions they reach (mirrors the closure
  // logic of analyze/perf.ts so pixel/vertex-only bodies are never scanned).
  const fnByName = new Map(module.functions.map((f) => [f.name, f]));
  const entries = new Set<string>();
  for (const t of module.techniques) {
    for (const p of t.passes) {
      for (const ep of p.entryPoints) {
        if (ep.kind === 'compute') entries.add(ep.name);
      }
    }
  }
  const reachable = reachableFrom(entries, fnByName, text);

  // groupshared declarations (global scope only; struct members and function
  // parameters cannot be groupshared in ReShade FX - vendor errors 3010).
  // Parsed before the loop scan so the atomic messages can distinguish an
  // LDS target from a global one; the footprint finding is still emitted
  // after the loop findings (stable finding order).
  const declRe = /\bgroupshared\s+([A-Za-z_][A-Za-z0-9_]*)\s+([A-Za-z_][A-Za-z0-9_]*)\s*/g;
  let dm: RegExpExecArray | null;
  const decls: { name: string; bytes: number | null; line: number }[] = [];
  const gsNames = new Set<string>();
  while ((dm = declRe.exec(text)) !== null) {
    const elemBytes = TYPE_BYTES[dm[1]];
    // Parse zero or more balanced `[ ... ]` dimension groups after the name.
    let p = dm.index + dm[0].length;
    const dims: string[] = [];
    let wellFormed = true;
    while (text[p] === '[') {
      let depth = 0;
      const start = p;
      while (p < text.length) {
        if (text[p] === '[') depth++;
        else if (text[p] === ']') {
          depth--;
          if (depth === 0) { p++; break; }
        }
        p++;
      }
      if (depth !== 0) { wellFormed = false; break; }
      dims.push(text.slice(start + 1, p - 1));
      while (p < text.length && (text[p] === ' ' || text[p] === '\t')) p++;
    }
    if (!wellFormed || !/[;,]/.test(text[p] ?? '')) continue; // not a plain declaration
    let bytes: number | null = elemBytes === undefined ? null : elemBytes;
    if (bytes !== null) {
      for (const dim of dims) {
        const factors = dim.replace(/\s+/g, '').split('*');
        if (factors.length === 0 || factors.some((f) => !/^\d+$/.test(f))) { bytes = null; break; }
        bytes = (bytes as number) * factors.reduce((a, f) => a * Number.parseInt(f, 10), 1);
      }
    }
    decls.push({ name: dm[2], bytes, line: lineAt(dm.index) });
    gsNames.add(dm[2]);
  }

  const wanted = new Set<string>([...BARRIER_INTRINSICS, ...ATOMIC_INTRINSICS]);
  const seenPositions = new Set<string>();

  /** Emit one finding per distinct (rule, call-site) inside a loop-body span. */
  const scanLoopBody = (fn: FxModule['functions'][number], bodyStart: number, s0: number, s1: number, body: string): void => {
    const loopBody = body.slice(s0, s1);
    const hits = input.lexicalIndex
      ? input.lexicalIndex.scanRange(bodyStart + s0, bodyStart + s1, wanted)
      : scanCode(loopBody, wanted);
    for (const hit of hits) {
      if (hit.kind !== 'call') continue;
      const rule = BARRIER_INTRINSICS.has(hit.name) ? 'PERF-BARRIER-IN-LOOP' : 'PERF-ATOMIC-IN-LOOP';
      const absPos = bodyStart + s0 + hit.pos;
      // Nested loops yield overlapping spans; dedupe one finding per call site.
      const key = `${rule}|${absPos}`;
      if (seenPositions.has(key)) continue;
      seenPositions.add(key);
      const outLine = lineAt(absPos);
      const loc = mapper.resolve(outLine);
      const isBarrier = BARRIER_INTRINSICS.has(hit.name);
      // LDS-target detection: the atomic's first argument names a groupshared
      // variable of this unit (base identifier, ignoring indexing/members).
      const firstArg = (hit.args?.[0] ?? '').trim();
      const base = firstArg.split(/[\[.]/, 1)[0]?.trim() ?? '';
      const isLds = !isBarrier && gsNames.has(base);
      const targetPart = base !== '' ? ` on '${base}'` : '';
      findings.push({
        rule,
        severity: 'warning',
        category: 'perf',
        file: loc.file,
        line: loc.line,
        column: 1,
        message: isBarrier
          ? `Group sync '${hit.name}()' inside a loop in '${fn.name}': all threads of the group must reach the same barrier sequence ("calls within diverging branches of a thread group are undefined" - MS Learn; ReShade FX barrier() lowers to GroupMemoryBarrierWithGroupSync). Only correct when every loop iteration count is group-uniform; consider restructuring to a single sync outside the loop.`
          : isLds
            ? `Atomic '${hit.name}()' on groupshared '${base}' inside a loop in '${fn.name}': groupshared atomics stay on-chip (no L2 round-trip) but still serialize per address within the group. The pattern is correct only when the algorithm needs per-iteration group-shared updates (e.g. work-list construction); prefer per-thread register accumulation with one aggregation when possible.`
            : `Atomic '${hit.name}()'${targetPart} inside a loop in '${fn.name}': global atomics serialize per address at the L2 slice (~1 op per L2 clock). Accumulate in a register inside the loop and aggregate once outside it (per-thread -> per-group -> single atomic ladder).`,
        snippet: snippetAt(outLine),
        contextHash: '',
      });
    }
  };

  for (const fn of module.functions) {
    if (!reachable.has(fn.name)) continue;
    const body = text.slice(fn.bodyStart, fn.bodyEnd);
    for (const [s0, s1] of loopSpans(body)) {
      scanLoopBody(fn, fn.bodyStart, s0, s1, body);
    }
    // do { ... } while (...); and do stmt; while (...); - loopSpans only
    // covers the trailing condition span, so do-bodies are scanned here
    // explicitly (zero overlap after dedupe). The keyword walk skips string
    // literals and comments so a "do" inside them can never open a phantom
    // span, and lastIndex-style progress is guaranteed on degenerate input.
    {
      const n = body.length;
      let i = 0;
      const isIdentChar = (c: string): boolean => /[A-Za-z0-9_]/.test(c);
      while (i < n) {
        const c = body[i];
        if (c === '"') {
          i++;
          while (i < n && body[i] !== '"') {
            if (body[i] === '\\') i++;
            i++;
          }
          i++;
          continue;
        }
        if (c === '/' && body[i + 1] === '/') {
          while (i < n && body[i] !== '\n') i++;
          continue;
        }
        if (c === '/' && body[i + 1] === '*') {
          i += 2;
          while (i < n && !(body[i] === '*' && body[i + 1] === '/')) i++;
          i += 2;
          continue;
        }
        if (c === 'd' && body.startsWith('do', i) && !isIdentChar(body[i - 1] ?? '') && !isIdentChar(body[i + 2] ?? '')) {
          let p = i + 2;
          while (p < n && (body[p] === ' ' || body[p] === '\t' || body[p] === '\n' || body[p] === '\r')) p++;
          if (body[p] === '{') {
            const close = matchBrace(body, p);
            if (close > p) scanLoopBody(fn, fn.bodyStart, p + 1, close, body);
            i = close > p ? close : p;
          } else {
            // Braceless statement body: ends at the top-level ';' (strings skipped).
            let e = p;
            while (e < n) {
              if (body[e] === '"') {
                e++;
                while (e < n && body[e] !== '"') {
                  if (body[e] === '\\') e++;
                  e++;
                }
                e++;
                continue;
              }
              if (body[e] === ';') break;
              e++;
            }
            if (e < n) scanLoopBody(fn, fn.bodyStart, p, e, body);
            i = e < n ? e : n;
          }
          continue;
        }
        i++;
      }
    }
  }

  // groupshared footprint (info): deterministic byte total where the element
  // type is known and every array dimension is a pure multiplication of
  // integer literals (macro-expanded by preprocessing); count-only otherwise.
  // Dimensions like `[16 * 16 * 2]` must size correctly; non-linear constant
  // expressions (e.g. `[(A + B).x * C]`) stay "unknown size" by design.
  if (decls.length > 0) {
    const computable = decls.filter((d) => d.bytes !== null);
    const totalBytes = computable.reduce((a, d) => a + (d.bytes ?? 0), 0);
    const unknown = decls.length - computable.length;
    const first = decls.reduce((a, d) => (d.line < a.line ? d : a), decls[0]);
    const loc = mapper.resolve(first.line);
    const sizePart = computable.length > 0
      ? `literal-sized total ${totalBytes} bytes (${(totalBytes / 1024).toFixed(1)} KiB of the 32768-byte D3D12 groupshared cap)`
      : '';
    const unknownPart = unknown > 0 ? `${unknown} declaration(s) with non-literal size/type` : '';
    findings.push({
      rule: 'PERF-GROUPSHARED-FOOTPRINT',
      severity: 'info',
      category: 'perf',
      file: loc.file,
      line: loc.line,
      column: 1,
      message: `Unit declares ${decls.length} groupshared object(s)${sizePart ? ` — ${sizePart}` : ''}${unknownPart ? ` — ${unknownPart}` : ''}. groupshared lives in on-chip SRAM: every KiB reduces resident thread groups (occupancy) and its cost must be paid back by cross-thread reuse (research cluster B1: reuse factor >= ~4).`,
      snippet: snippetAt(first.line),
      contextHash: '',
    });
  }

  return findings;
}
