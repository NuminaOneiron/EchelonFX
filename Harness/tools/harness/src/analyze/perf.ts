/**
 * Static performance cost model, per technique, over a preprocessed unit.
 *
 * This is a heuristic model, not a profiler. It counts:
 *  - texture sample operations and estimated texel fetches reachable from each
 *    pass entry point through the intra-unit call graph,
 *  - an ALU weight (arithmetic operators + math intrinsic calls),
 *  - loops, [unroll] attributes, branches inside loops, discards,
 *  - render target bindings and MRT usage (from raw module parsing),
 *  - an approximate texture memory footprint (computed by the caller),
 *  - redundant identical sample expressions (same intrinsic + same argument
 *    text evaluated more than once inside one function body), counted only
 *    when the occurrences share the same innermost enclosing loop (or are
 *    all loop-free): identical text in different loops is the split-unroll /
 *    per-mode-branch shape where runtime coordinates are not proven equal.
 *
 * Compute passes report per-thread costs; their sample counts are NOT folded
 * into per-pixel numbers (dispatch sizes make that meaningless statically) --
 * this approximation is documented in docs/LIMITATIONS.md.
 */
import type { Finding, FxModule, PerfMetrics } from '../types.ts';
import {
  MATH_INTRINSICS, SAMPLE_INTRINSICS, WRITE_INTRINSICS,
  allLoopBodySpans, loopSpans, scanCode, type LexicalIndex,
} from './shared.ts';

export interface PerfInput {
  preprocessed: string;
  module: FxModule;
  mapperFileFor: (line: number) => { file: string; line: number };
  textureFootprintBytes: number;
  /** Shared translation-unit token index; range queries avoid rescanning bodies. */
  lexicalIndex?: LexicalIndex;
}

interface FnStats {
  sampleOps: number;
  texelFetches: number;
  writeOps: number;
  aluWeight: number;
  loops: number;
  unrolledLoops: number;
  branchesInLoops: number;
  /** Branches in loops not individually marked [unroll]; do not hide these because another loop is unrolled. */
  nonUnrolledLoopBranches: number;
  discards: number;
  redundantSampleExpressions: number;
}

type BodyScan = FnStats;

/** Pure scan of one function body. */
function scanBody(body: string, lexicalIndex?: LexicalIndex, bodyStart = 0): BodyScan {
  const st: BodyScan = {
    sampleOps: 0, texelFetches: 0, writeOps: 0, aluWeight: 0,
    loops: 0, unrolledLoops: 0, branchesInLoops: 0, nonUnrolledLoopBranches: 0, discards: 0,
    redundantSampleExpressions: 0,
  };
  const wanted = new Set<string>([...SAMPLE_INTRINSICS, ...WRITE_INTRINSICS, ...MATH_INTRINSICS]);
  const hits = lexicalIndex
    ? lexicalIndex.scanRange(bodyStart, bodyStart + body.length, wanted)
    : scanCode(body, wanted);
  // Loop-aware duplicate detection: a textually identical sample expression
  // is only POTENTIALLY redundant when its occurrences share the same
  // innermost enclosing loop (or are all loop-free, i.e. in the same
  // straight-line region). Identical text in DIFFERENT loops is the standard
  // split-unroll mitigation shape (the X3511 mirror pairs) and the standard
  // per-mode branch shape (e.g. EFX_CA_Source's mode loops): the loop index
  // or the enclosing branch differs between the occurrences, so runtime
  // coordinates are not proven equal and caching the fetch is not proven
  // safe. Same-loop and loop-free duplicates remain reported: those execute
  // sequentially in one code path, where a cached local is applicable unless
  // a loop variable is reassigned between the occurrences (which the finding
  // message still asks the reader to verify first).
  const allLoops = allLoopBodySpans(body);
  const innermostLoopOf = (pos: number): [number, number] | null => {
    let inner: [number, number] | null = null;
    for (const span of allLoops) {
      if (span[0] <= pos && pos <= span[1]) {
        if (inner === null || span[1] - span[0] < inner[1] - inner[0]) inner = span;
      }
    }
    return inner;
  };
  const sampleExpr = new Map<string, Array<[number, number] | null>>();
  for (const h of hits) {
    if (h.kind !== 'call') continue;
    if (SAMPLE_INTRINSICS.has(h.name)) {
      st.sampleOps++;
      st.texelFetches += h.name.includes('gather') ? 4 : 1;
      const expr = `${h.name}(${(h.args ?? []).map((a) => a.replace(/\s+/g, '')).join(',')})`;
      let occurrences = sampleExpr.get(expr);
      if (!occurrences) { occurrences = []; sampleExpr.set(expr, occurrences); }
      occurrences.push(innermostLoopOf(h.pos));
    } else if (WRITE_INTRINSICS.has(h.name)) {
      st.writeOps++;
    } else if (MATH_INTRINSICS.has(h.name)) {
      st.aluWeight++;
    }
  }
  for (const [, occurrences] of sampleExpr) {
    if (occurrences.length <= 1) continue;
    // Group the occurrences by their innermost enclosing loop identity; only
    // within-group repetition counts (see the comment above the scan).
    const perLoop = new Map<string, number>();
    for (const ctx of occurrences) {
      const key = ctx === null ? 'loop-free' : `${ctx[0]}:${ctx[1]}`;
      perLoop.set(key, (perLoop.get(key) ?? 0) + 1);
    }
    for (const [, n] of perLoop) if (n > 1) st.redundantSampleExpressions += n - 1;
  }

  for (const h of hits) {
    if (h.kind === 'operator') st.aluWeight++;
  }
  st.aluWeight += (body.match(/\?/g) ?? []).length; // ternaries (approximate: includes rare ? in strings)
  const spans = loopSpans(body);
  st.loops = spans.length;
  for (const [s0, s1] of spans) {
    // `loopSpans` returns the opening-brace offset for a loop body. Locate the
    // nearest preceding loop header, then require [unroll] to be the trailing
    // annotation directly before that header. A broad look-behind can wrongly
    // inherit [unroll] from a preceding, unrelated loop.
    const prefix = body.slice(0, s0);
    const loopHeaders = [...prefix.matchAll(/\b(?:for|while)\s*\(/g)];
    const loopStart = loopHeaders.length > 0 ? loopHeaders[loopHeaders.length - 1].index : undefined;
    const beforeHeader = loopStart === undefined ? '' : prefix.slice(Math.max(0, loopStart - 80), loopStart);
    const isUnrolled = /\[\s*unroll\s*\]\s*$/.test(beforeHeader);
    if (isUnrolled) st.unrolledLoops++;
    const bodyText = body.slice(s0, s1);
    const branchCount = (bodyText.match(/\bif\b|\?|&&|\|\|/g) ?? []).length;
    st.branchesInLoops += branchCount;
    if (!isUnrolled) st.nonUnrolledLoopBranches += branchCount;
  }
  st.discards += (body.match(/\bdiscard\b/g) ?? []).length;
  return st;
}

export function analyzePerf(input: PerfInput): PerfMetrics {
  const { preprocessed: text, module } = input;

  const fnByName = new Map(module.functions.map((f) => [f.name, f]));
  const bodyOf = (name: string): string | null => {
    const f = fnByName.get(name);
    return f ? text.slice(f.bodyStart, f.bodyEnd) : null;
  };

  const statsCache = new Map<string, FnStats>();
  const statsOf = (name: string): FnStats => {
    const hit = statsCache.get(name);
    if (hit) return hit;
    const fn = fnByName.get(name);
    const body = fn ? text.slice(fn.bodyStart, fn.bodyEnd) : null;
    const st = body && fn ? scanBody(body, input.lexicalIndex, fn.bodyStart) : emptyStats();
    statsCache.set(name, st);
    return st;
  };

  const calleesCache = new Map<string, string[]>();
  const calleesOf = (name: string): string[] => {
    const hit = calleesCache.get(name);
    if (hit) return hit;
    const body = bodyOf(name);
    const set = new Set<string>();
    if (body) {
      const re = /\b([A-Za-z_][A-Za-z0-9_]*)\s*\(/g;
      let m: RegExpExecArray | null;
      while ((m = re.exec(body)) !== null) {
        if (fnByName.has(m[1])) set.add(m[1]);
      }
    }
    const arr = [...set];
    calleesCache.set(name, arr);
    return arr;
  };

  const emptyStats = (): FnStats => ({
    sampleOps: 0, texelFetches: 0, writeOps: 0, aluWeight: 0,
    loops: 0, unrolledLoops: 0, branchesInLoops: 0, nonUnrolledLoopBranches: 0, discards: 0,
    redundantSampleExpressions: 0,
  });

  const aggregate = (entry: string): FnStats => {
    const seen = new Set<string>();
    const total = emptyStats();
    const visit = (name: string) => {
      if (seen.has(name)) return;
      seen.add(name);
      const st = statsOf(name);
      total.sampleOps += st.sampleOps;
      total.texelFetches += st.texelFetches;
      total.writeOps += st.writeOps;
      total.aluWeight += st.aluWeight;
      total.loops += st.loops;
      total.unrolledLoops += st.unrolledLoops;
      total.branchesInLoops += st.branchesInLoops;
      total.nonUnrolledLoopBranches += st.nonUnrolledLoopBranches;
      total.discards += st.discards;
      total.redundantSampleExpressions += st.redundantSampleExpressions;
      for (const callee of calleesOf(name)) visit(callee);
    };
    visit(entry);
    return total;
  };

  const techniques: PerfMetrics['techniques'] = [];
  const warnings: Finding[] = [];
  let redundantTotal = 0;

  for (const t of module.techniques) {
    let renderTargetBindings = 0;
    let maxSimultaneousTargets = 0;
    let samplesPerPixel = 0;
    let texelFetchesPerPixel = 0;
    let aluWeight = 0;
    let loops = 0;
    let unrolledLoops = 0;
    let branchesInLoops = 0;
    let discards = 0;
    for (const p of t.passes) {
      renderTargetBindings += p.renderTargets.length;
      maxSimultaneousTargets = Math.max(maxSimultaneousTargets, p.renderTargets.length);
      for (const ep of p.entryPoints) {
        const agg = aggregate(ep.name);
        redundantTotal += agg.redundantSampleExpressions;
        if (ep.kind !== 'compute') {
          samplesPerPixel += agg.sampleOps;
          texelFetchesPerPixel += agg.texelFetches;
        }
        aluWeight += agg.aluWeight;
        loops += agg.loops;
        unrolledLoops += agg.unrolledLoops;
        branchesInLoops += agg.branchesInLoops;
        discards += agg.discards;
        if (agg.redundantSampleExpressions > 0) {
          const loc = input.mapperFileFor(t.line);
          warnings.push({
            rule: 'PERF-REDUNDANT-SAMPLE',
            severity: 'warning',
            category: 'perf',
            file: loc.file,
            line: loc.line,
            column: 1,
            message: `Technique '${t.name}': ${agg.redundantSampleExpressions} textually identical sampler+coordinate expression(s) in '${ep.name}'. If the coordinates are loop-invariant between occurrences, cache the result in a local; verify first - textual equality does not prove runtime equality when loop indices or sampled-coordinate variables are mutated between occurrences.`,
            snippet: '',
            contextHash: '',
            technique: t.name,
          });
        }
        if (agg.nonUnrolledLoopBranches > 0) {
          const loc = input.mapperFileFor(t.line);
          warnings.push({
            rule: 'PERF-BRANCH-IN-LOOP',
            severity: 'info',
            category: 'perf',
            file: loc.file,
            line: loc.line,
            column: 1,
            message: `Technique '${t.name}': ${agg.nonUnrolledLoopBranches} branch condition(s) inside non-[unroll] loop(s) reachable from '${ep.name}'; another unrolled loop in the same call path does not remove divergence risk. Branching can serialize on some GPUs.`,
            snippet: '',
            contextHash: '',
            technique: t.name,
          });
        }
      }
    }
    techniques.push({
      name: t.name,
      passes: t.passes.length,
      renderTargetBindings,
      samplesPerPixel,
      texelFetchesPerPixel,
      aluWeight,
      loops,
      unrolledLoops,
      branchesInLoops,
      discards,
      maxSimultaneousTargets,
    });
  }

  const totalPasses = techniques.reduce((a, t) => a + t.passes, 0);
  return {
    techniques,
    totals: {
      techniques: techniques.length,
      passes: totalPasses,
      totalPasses,
      totalSamplesPerPixel: techniques.reduce((a, t) => a + t.samplesPerPixel, 0),
      totalTextureFootprintBytes: input.textureFootprintBytes,
      estimatedAluWeight: techniques.reduce((a, t) => a + t.aluWeight, 0),
      redundantSampleExpressions: redundantTotal,
      maxTechniqueSamplesPerPixel: techniques.reduce((a, t) => Math.max(a, t.samplesPerPixel), 0),
    },
    warnings,
  };
}
