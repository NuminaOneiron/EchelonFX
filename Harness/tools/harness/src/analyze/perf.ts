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

/**
 * A direct if/else-if/else dispatch is a set of mutually exclusive paths.
 * The estimator should charge the most expensive alternative, not the sum of
 * algorithms that cannot execute together. Conditions remain in the parent
 * function's common cost. Only braced alternatives are recognized: when the
 * shape is ambiguous, retaining the old additive estimate is conservative.
 */
interface ExclusiveCallGraph {
  common: string[];
  alternatives: string[][][];
}

interface SourceSpan {
  start: number;
  end: number;
}

function skipTrivia(text: string, from: number): number {
  let i = from;
  while (i < text.length) {
    if (/\s/.test(text[i])) { i++; continue; }
    if (text[i] === '/' && text[i + 1] === '/') {
      i += 2;
      while (i < text.length && text[i] !== '\n') i++;
      continue;
    }
    if (text[i] === '/' && text[i + 1] === '*') {
      i += 2;
      while (i < text.length && !(text[i] === '*' && text[i + 1] === '/')) i++;
      i = Math.min(text.length, i + 2);
      continue;
    }
    break;
  }
  return i;
}

function isKeywordAt(text: string, at: number, keyword: string): boolean {
  if (text.slice(at, at + keyword.length) !== keyword) return false;
  const before = at > 0 ? text[at - 1] : '';
  const after = text[at + keyword.length] ?? '';
  return !/[A-Za-z0-9_]/.test(before) && !/[A-Za-z0-9_]/.test(after);
}

function matchingDelimiter(text: string, openAt: number, open: string, close: string): number {
  if (text[openAt] !== open) return -1;
  let depth = 0;
  for (let i = openAt; i < text.length; i++) {
    const ch = text[i];
    if (ch === '"') {
      i++;
      while (i < text.length && text[i] !== '"') {
        if (text[i] === '\\') i++;
        i++;
      }
      continue;
    }
    if (ch === '/' && text[i + 1] === '/') {
      i += 2;
      while (i < text.length && text[i] !== '\n') i++;
      continue;
    }
    if (ch === '/' && text[i + 1] === '*') {
      i += 2;
      while (i < text.length && !(text[i] === '*' && text[i + 1] === '/')) i++;
      i++;
      continue;
    }
    if (ch === open) depth++;
    else if (ch === close && --depth === 0) return i;
  }
  return -1;
}

/** Parse an if (condition) { ... } arm and return its braced body. */
function parseIfArm(text: string, ifAt: number): { body: SourceSpan; after: number } | null {
  if (!isKeywordAt(text, ifAt, 'if')) return null;
  let i = skipTrivia(text, ifAt + 2);
  if (text[i] !== '(') return null;
  const conditionEnd = matchingDelimiter(text, i, '(', ')');
  if (conditionEnd < 0) return null;
  i = skipTrivia(text, conditionEnd + 1);
  if (text[i] !== '{') return null;
  const bodyEnd = matchingDelimiter(text, i, '{', '}');
  if (bodyEnd < 0) return null;
  return { body: { start: i + 1, end: bodyEnd }, after: bodyEnd + 1 };
}

/**
 * Find complete braced if/else-if/else chains without entering strings or
 * comments. Nested chains inside an already recognized alternative are kept
 * within that alternative's cost; this intentionally errs toward over-counting
 * nested work rather than assuming nested branches are mutually exclusive.
 */
function exclusiveBranchSpans(text: string): Array<{ start: number; end: number; branches: SourceSpan[] }> {
  const chains: Array<{ start: number; end: number; branches: SourceSpan[] }> = [];
  const occupied: SourceSpan[] = [];
  for (let i = 0; i < text.length;) {
    const ch = text[i];
    if (ch === '"') {
      i++;
      while (i < text.length && text[i] !== '"') {
        if (text[i] === '\\') i++;
        i++;
      }
      i++;
      continue;
    }
    if (ch === '/' && text[i + 1] === '/') {
      i += 2;
      while (i < text.length && text[i] !== '\n') i++;
      continue;
    }
    if (ch === '/' && text[i + 1] === '*') {
      i += 2;
      while (i < text.length && !(text[i] === '*' && text[i + 1] === '/')) i++;
      i = Math.min(text.length, i + 2);
      continue;
    }
    if (!isKeywordAt(text, i, 'if') || occupied.some((span) => i >= span.start && i < span.end)) {
      i++;
      continue;
    }

    const first = parseIfArm(text, i);
    if (!first) { i += 2; continue; }
    const branches: SourceSpan[] = [first.body];
    let after = first.after;
    while (true) {
      const elseAt = skipTrivia(text, after);
      if (!isKeywordAt(text, elseAt, 'else')) break;
      const next = skipTrivia(text, elseAt + 4);
      if (isKeywordAt(text, next, 'if')) {
        const arm = parseIfArm(text, next);
        if (!arm) break;
        branches.push(arm.body);
        after = arm.after;
        continue;
      }
      if (text[next] !== '{') break;
      const elseEnd = matchingDelimiter(text, next, '{', '}');
      if (elseEnd < 0) break;
      branches.push({ start: next + 1, end: elseEnd });
      after = elseEnd + 1;
      break;
    }

    if (branches.length > 1) {
      chains.push({ start: i, end: after, branches });
      occupied.push({ start: i, end: after });
      i = after;
    } else {
      i += 2;
    }
  }
  return chains;
}

/** Collect user-defined function calls from a source range, excluding spans. */
function collectCallees(
  body: string,
  functions: ReadonlyMap<string, unknown>,
  start = 0,
  end = body.length,
  excluded: SourceSpan[] = [],
): string[] {
  const found = new Set<string>();
  for (let i = start; i < end;) {
    const ch = body[i];
    if (ch === '"') {
      i++;
      while (i < end && body[i] !== '"') {
        if (body[i] === '\\') i++;
        i++;
      }
      i++;
      continue;
    }
    if (ch === '/' && body[i + 1] === '/') {
      i += 2;
      while (i < end && body[i] !== '\n') i++;
      continue;
    }
    if (ch === '/' && body[i + 1] === '*') {
      i += 2;
      while (i < end && !(body[i] === '*' && body[i + 1] === '/')) i++;
      i = Math.min(end, i + 2);
      continue;
    }
    if (/[A-Za-z_]/.test(ch)) {
      const begin = i++;
      while (i < end && /[A-Za-z0-9_]/.test(body[i])) i++;
      const name = body.slice(begin, i);
      if (!functions.has(name)) continue;
      const next = skipTrivia(body, i);
      if (body[next] !== '(' || excluded.some((span) => begin >= span.start && begin < span.end)) continue;
      found.add(name);
      continue;
    }
    i++;
  }
  return [...found];
}

/** Add or compare the scalar fields of the static per-function cost model. */
function addStats(target: FnStats, source: FnStats): void {
  target.sampleOps += source.sampleOps;
  target.texelFetches += source.texelFetches;
  target.writeOps += source.writeOps;
  target.aluWeight += source.aluWeight;
  target.loops += source.loops;
  target.unrolledLoops += source.unrolledLoops;
  target.branchesInLoops += source.branchesInLoops;
  target.nonUnrolledLoopBranches += source.nonUnrolledLoopBranches;
  target.discards += source.discards;
  target.redundantSampleExpressions += source.redundantSampleExpressions;
}

function maxStats(a: FnStats, b: FnStats): FnStats {
  return {
    sampleOps: Math.max(a.sampleOps, b.sampleOps),
    texelFetches: Math.max(a.texelFetches, b.texelFetches),
    writeOps: Math.max(a.writeOps, b.writeOps),
    aluWeight: Math.max(a.aluWeight, b.aluWeight),
    loops: Math.max(a.loops, b.loops),
    unrolledLoops: Math.max(a.unrolledLoops, b.unrolledLoops),
    branchesInLoops: Math.max(a.branchesInLoops, b.branchesInLoops),
    nonUnrolledLoopBranches: Math.max(a.nonUnrolledLoopBranches, b.nonUnrolledLoopBranches),
    discards: Math.max(a.discards, b.discards),
    redundantSampleExpressions: Math.max(a.redundantSampleExpressions, b.redundantSampleExpressions),
  };
}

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

  const calleesCache = new Map<string, ExclusiveCallGraph>();
  const calleesOf = (name: string): ExclusiveCallGraph => {
    const hit = calleesCache.get(name);
    if (hit) return hit;
    const body = bodyOf(name);
    if (!body) {
      const empty = { common: [], alternatives: [] };
      calleesCache.set(name, empty);
      return empty;
    }
    const chains = exclusiveBranchSpans(body);
    const excluded = chains.flatMap((chain) => chain.branches);
    const graph: ExclusiveCallGraph = {
      common: collectCallees(body, fnByName, 0, body.length, excluded),
      alternatives: chains.map((chain) => chain.branches.map((branch) =>
        collectCallees(body, fnByName, branch.start, branch.end))),
    };
    calleesCache.set(name, graph);
    return graph;
  };

  const emptyStats = (): FnStats => ({
    sampleOps: 0, texelFetches: 0, writeOps: 0, aluWeight: 0,
    loops: 0, unrolledLoops: 0, branchesInLoops: 0, nonUnrolledLoopBranches: 0, discards: 0,
    redundantSampleExpressions: 0,
  });

  const aggregate = (entry: string): FnStats => {
    const total = emptyStats();
    const visitedCommon = new Set<string>();

    const visit = (name: string, visited: Set<string>, into: FnStats): void => {
      if (visited.has(name)) return;
      visited.add(name);
      addStats(into, statsOf(name));
      const graph = calleesOf(name);

      // Calls outside recognized alternatives execute on the same path and
      // are charged normally, including calls made by branch conditions.
      for (const callee of graph.common) visit(callee, visited, into);

      // Each branch is analyzed with a copy of the common visited set. The
      // component-wise maximum is a conservative upper bound for one selected
      // arm while avoiding the false sum of mutually exclusive algorithms.
      for (const alternatives of graph.alternatives) {
        let worst = emptyStats();
        for (const branchCalls of alternatives) {
          const branchVisited = new Set(visited);
          const branchCost = emptyStats();
          for (const callee of branchCalls) visit(callee, branchVisited, branchCost);
          worst = maxStats(worst, branchCost);
        }
        addStats(into, worst);
      }
    };

    visit(entry, visitedCommon, total);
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
