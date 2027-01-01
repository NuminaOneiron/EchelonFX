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
 * Parse mutually exclusive if/else chains recursively. Guard/loop blocks are
 * traversed as scopes so nested implementation dispatches remain alternatives.
 * Unbraced or ambiguous statements remain on the conservative additive path.
 */
interface ExclusiveCallGraph {
  common: string[];
  alternatives: ExclusiveCallGraph[][];
}

interface SourceSpan { start: number; end: number; }
interface ParsedIfArm { condition: SourceSpan; body: SourceSpan; after: number; }
interface ParsedIfChain { conditions: SourceSpan[]; alternatives: ExclusiveCallGraph[]; after: number; }

function skipTrivia(text: string, from: number, end = text.length): number {
  let i = from;
  while (i < end) {
    if (/\s/.test(text[i])) { i++; continue; }
    if (text[i] === '/' && text[i + 1] === '/') {
      i += 2; while (i < end && text[i] !== '\n') i++; continue;
    }
    if (text[i] === '/' && text[i + 1] === '*') {
      i += 2;
      while (i < end && !(text[i] === '*' && text[i + 1] === '/')) i++;
      i = Math.min(end, i + 2); continue;
    }
    break;
  }
  return i;
}

function isKeywordAt(text: string, at: number, keyword: string): boolean {
  if (at < 0 || text.slice(at, at + keyword.length) !== keyword) return false;
  const before = at > 0 ? text[at - 1] : '';
  const after = text[at + keyword.length] ?? '';
  return !/[A-Za-z0-9_]/.test(before) && !/[A-Za-z0-9_]/.test(after);
}

function matchingDelimiter(text: string, openAt: number, open: string, close: string, end = text.length): number {
  if (text[openAt] !== open) return -1;
  let depth = 0;
  for (let i = openAt; i < end; i++) {
    const ch = text[i];
    if (ch === '"') {
      i++;
      while (i < end && text[i] !== '"') {
        if (text[i] === '\\') i++;
        i++;
      }
      continue;
    }
    if (ch === '/' && text[i + 1] === '/') {
      i += 2; while (i < end && text[i] !== '\n') i++; continue;
    }
    if (ch === '/' && text[i + 1] === '*') {
      i += 2;
      while (i < end && !(text[i] === '*' && text[i + 1] === '/')) i++;
      i++; continue;
    }
    if (ch === open) depth++;
    else if (ch === close && --depth === 0) return i;
  }
  return -1;
}

/** Parse a braced if condition and body. */
function parseIfArm(text: string, ifAt: number, end: number): ParsedIfArm | null {
  if (!isKeywordAt(text, ifAt, 'if')) return null;
  let i = skipTrivia(text, ifAt + 2, end);
  if (text[i] !== '(') return null;
  const conditionEnd = matchingDelimiter(text, i, '(', ')', end);
  if (conditionEnd < 0) return null;
  const condition = { start: i + 1, end: conditionEnd };
  i = skipTrivia(text, conditionEnd + 1, end);
  if (text[i] !== '{') return null;
  const bodyEnd = matchingDelimiter(text, i, '{', '}', end);
  if (bodyEnd < 0) return null;
  return { condition, body: { start: i + 1, end: bodyEnd }, after: bodyEnd + 1 };
}

function collectCallees(
  body: string, functions: ReadonlyMap<string, unknown>,
  start = 0, end = body.length,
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
      i += 2; while (i < end && body[i] !== '\n') i++; continue;
    }
    if (ch === '/' && body[i + 1] === '*') {
      i += 2;
      while (i < end && !(body[i] === '*' && body[i + 1] === '/')) i++;
      i = Math.min(end, i + 2); continue;
    }
    if (/[A-Za-z_]/.test(ch)) {
      const begin = i++;
      while (i < end && /[A-Za-z0-9_]/.test(body[i])) i++;
      const name = body.slice(begin, i);
      if (functions.has(name) && body[skipTrivia(body, i, end)] === '(') found.add(name);
      continue;
    }
    i++;
  }
  return [...found];
}

function parseIfChain(
  text: string, ifAt: number, end: number, functions: ReadonlyMap<string, unknown>,
): ParsedIfChain | null {
  const first = parseIfArm(text, ifAt, end);
  if (!first) return null;
  const conditions = [first.condition];
  const alternatives = [parseCallScope(text, functions, first.body.start, first.body.end)];
  let after = first.after;
  let hasFinalElse = false;

  while (true) {
    const elseAt = skipTrivia(text, after, end);
    if (!isKeywordAt(text, elseAt, 'else')) break;
    const next = skipTrivia(text, elseAt + 4, end);
    if (isKeywordAt(text, next, 'if')) {
      const arm = parseIfArm(text, next, end);
      if (!arm) return null;
      conditions.push(arm.condition);
      alternatives.push(parseCallScope(text, functions, arm.body.start, arm.body.end));
      after = arm.after;
      continue;
    }
    if (text[next] !== '{') return null;
    const bodyEnd = matchingDelimiter(text, next, '{', '}', end);
    if (bodyEnd < 0) return null;
    alternatives.push(parseCallScope(text, functions, next + 1, bodyEnd));
    after = bodyEnd + 1;
    hasFinalElse = true;
    break;
  }

  if (!hasFinalElse) alternatives.push({ common: [], alternatives: [] });
  return { conditions, alternatives, after };
}

/**
 * Build a lexical-scope call graph. Calls in conditions are common work;
 * alternative bodies are evaluated as separate paths. Other braced scopes
 * (including loops) are recursively traversed and add their own groups.
 */
function parseCallScope(
  text: string, functions: ReadonlyMap<string, unknown>, start: number, end: number,
): ExclusiveCallGraph {
  const common = new Set<string>();
  const alternatives: ExclusiveCallGraph[][] = [];
  let rangeStart = start;

  for (let i = start; i < end;) {
    const ch = text[i];
    if (ch === '"') {
      i++;
      while (i < end && text[i] !== '"') {
        if (text[i] === '\\') i++;
        i++;
      }
      i++;
      continue;
    }
    if (ch === '/' && text[i + 1] === '/') {
      i += 2; while (i < end && text[i] !== '\n') i++; continue;
    }
    if (ch === '/' && text[i + 1] === '*') {
      i += 2;
      while (i < end && !(text[i] === '*' && text[i + 1] === '/')) i++;
      i = Math.min(end, i + 2); continue;
    }

    if (isKeywordAt(text, i, 'if')) {
      const chain = parseIfChain(text, i, end, functions);
      if (chain) {
        for (const name of collectCallees(text, functions, rangeStart, i)) common.add(name);
        for (const condition of chain.conditions) {
          for (const name of collectCallees(text, functions, condition.start, condition.end)) common.add(name);
        }
        alternatives.push(chain.alternatives);
        i = chain.after;
        rangeStart = i;
        continue;
      }
    }

    if (ch === '{') {
      const blockEnd = matchingDelimiter(text, i, '{', '}', end);
      if (blockEnd >= 0) {
        for (const name of collectCallees(text, functions, rangeStart, i)) common.add(name);
        const nested = parseCallScope(text, functions, i + 1, blockEnd);
        for (const name of nested.common) common.add(name);
        alternatives.push(...nested.alternatives);
        i = blockEnd + 1;
        rangeStart = i;
        continue;
      }
    }
    i++;
  }

  for (const name of collectCallees(text, functions, rangeStart, end)) common.add(name);
  return { common: [...common], alternatives };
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
    const graph = body
      ? parseCallScope(body, fnByName, 0, body.length)
      : { common: [], alternatives: [] };
    calleesCache.set(name, graph);
    return graph;
  };

  const emptyStats = (): FnStats => ({
    sampleOps: 0, texelFetches: 0, writeOps: 0, aluWeight: 0,
    loops: 0, unrolledLoops: 0, branchesInLoops: 0, nonUnrolledLoopBranches: 0, discards: 0,
    redundantSampleExpressions: 0,
  });

  const aggregate = (entry: string): FnStats => {
    /**
     * Track complete reachable-function sets for feasible branch combinations.
     * This avoids counting one helper repeatedly across separate if statements,
     * while still allowing a later independent condition to execute a helper
     * that was in a different arm of an earlier dispatch.
     */
    interface PathState {
      visited: Set<string>;
      cost: FnStats;
    }

    const maxPathStates = 256;
    const stateKey = (state: PathState): string => [...state.visited].sort().join('\0');

    const pruneStates = (states: PathState[]): PathState[] => {
      const unique = new Map<string, PathState>();
      for (const state of states) unique.set(stateKey(state), state);
      const candidates = [...unique.values()];

      // If one state already contains every function from another state, it
      // dominates the smaller state: all static cost fields are non-negative.
      const maximal = candidates.filter((candidate, index) => !candidates.some((other, otherIndex) =>
        index !== otherIndex &&
        other.visited.size > candidate.visited.size &&
        [...candidate.visited].every((name) => other.visited.has(name)),
      ));

      if (maximal.length <= maxPathStates) return maximal;

      // Path explosion is bounded deterministically. The union of all reachable
      // helpers is a conservative fallback, equivalent to the legacy
      // all-alternatives call-graph upper bound for this scope.
      const union = new Set<string>();
      for (const state of maximal) for (const name of state.visited) union.add(name);
      const cost = emptyStats();
      for (const name of union) addStats(cost, statsOf(name));
      return [{ visited: union, cost }];
    };

    function visitScope(graph: ExclusiveCallGraph, states: PathState[]): PathState[] {
      let current = states;

      // Common calls occur on every path through this lexical scope.
      for (const callee of graph.common) {
        current = pruneStates(current.flatMap((state) => visitFunction(callee, state)));
      }

      // Each branch group represents sequential alternatives. Expand every
      // feasible incoming path by each arm, then prune dominated path states.
      for (const alternatives of graph.alternatives) {
        const expanded: PathState[] = [];
        for (const state of current) {
          for (const branchGraph of alternatives) {
            expanded.push(...visitScope(branchGraph, [{
              visited: new Set(state.visited),
              cost: { ...state.cost },
            }]));
          }
        }
        current = pruneStates(expanded);
      }
      return current;
    }

    function visitFunction(name: string, state: PathState): PathState[] {
      if (state.visited.has(name)) return [state];
      const next: PathState = {
        visited: new Set(state.visited),
        cost: { ...state.cost },
      };
      next.visited.add(name);
      addStats(next.cost, statsOf(name));
      return visitScope(calleesOf(name), [next]);
    }

    const completed = visitFunction(entry, {
      visited: new Set<string>(),
      cost: emptyStats(),
    });
    const total = emptyStats();
    for (const state of completed) {
      const worst = maxStats(total, state.cost);
      Object.assign(total, worst);
    }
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
