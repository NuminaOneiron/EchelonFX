/**
 * Analyzer registry: runs all analyzers over preprocessed units, applies the
 * warnings allowlist, computes context hashes, and returns the final findings.
 */
import type { Finding, FxModule, RuntimeScenario } from '../types.ts';
import type { AllowlistEntry } from '../config.ts';
import { LineMapper, lineOf, lineStartsOf, parseModule } from '../fxlang.ts';
import { contextHash } from '../util.ts';
import { analyzeNumerics } from './numerics.ts';
import { analyzePortability } from './portability.ts';
import { analyzeCompute, BARRIER_INTRINSICS, ATOMIC_INTRINSICS } from './compute.ts';
import { analyzeFxCompat, ALU_INTRINSICS } from './fxccompat.ts';
import { LexicalIndex, MATH_INTRINSICS, SAMPLE_INTRINSICS, WRITE_INTRINSICS } from './shared.ts';
import type { PhaseProfiler } from '../profiling.ts';

export interface AnalyzeUnitInput {
  unitName: string;
  preprocessed: string;
  scenario: RuntimeScenario;
  scenarioName: string;
  /** Reuse a command-level index across all analyzers for this preprocessed unit. */
  lexicalIndex?: LexicalIndex;
  /** Optional phase timer supplied by the pipeline; timings are report-only. */
  profiler?: PhaseProfiler;
}

const INDEXED_CALLS = new Set<string>([
  ...MATH_INTRINSICS, ...SAMPLE_INTRINSICS, ...WRITE_INTRINSICS,
  ...BARRIER_INTRINSICS, ...ATOMIC_INTRINSICS, ...ALU_INTRINSICS,
]);

/** Build the shared, filtered token/line index once for a preprocessed unit. */
export function createAnalysisLexicalIndex(text: string): LexicalIndex {
  return new LexicalIndex(text, INDEXED_CALLS);
}

/** Run numerics + portability + compute over one preprocessed translation unit. */
export function analyzeUnit(input: AnalyzeUnitInput): Finding[] {
  const mapper = new LineMapper(input.preprocessed);
  const text = input.preprocessed;
  const fxModule: FxModule = input.profiler
    ? input.profiler.measure('parse-module', () => parseModule(text, input.unitName))
    : parseModule(text, input.unitName);

  // One index amortizes source-position lookup across all analyzers. Binary
  // search avoids rescanning the entire preprocessed unit for each finding.
  const lexicalIndex = input.lexicalIndex ?? (input.profiler
    ? input.profiler.measure('lexical-index', () => createAnalysisLexicalIndex(text))
    : createAnalysisLexicalIndex(text));
  const lineStarts = lexicalIndex.lineStarts;
  const lineOfPos = (pos: number): number => lineOf(lineStarts, pos);

  const numerics = input.profiler
    ? input.profiler.measure('analyze-numerics', () => analyzeNumerics({ preprocessed: text, mapper, unitName: input.unitName, lineStarts, lexicalIndex }))
    : analyzeNumerics({ preprocessed: text, mapper, unitName: input.unitName, lineStarts, lexicalIndex });
  const portabilityInput = {
    preprocessed: text,
    module: fxModule,
    mapperFileFor: (l: number) => mapper.resolve(l),
    unitName: input.unitName,
    textLineOfPos: lineOfPos,
    lineStarts,
    lexicalIndex,
  };
  const portability = input.profiler
    ? input.profiler.measure('analyze-portability', () => analyzePortability(portabilityInput))
    : analyzePortability(portabilityInput);

  const compute = input.profiler
    ? input.profiler.measure('analyze-compute', () => analyzeCompute({ preprocessed: text, module: fxModule, mapper, unitName: input.unitName, lineStarts, lexicalIndex }))
    : analyzeCompute({ preprocessed: text, module: fxModule, mapper, unitName: input.unitName, lineStarts, lexicalIndex });

  // FXC parity layer: D3D-compiler failure classes (X3571 pow domain, X3511
  // forced-unroll cascades, compile-OOM blowups) the vendored FX compiler
  // cannot surface.
  const fxCompat = input.profiler
    ? input.profiler.measure('analyze-fxc-compat', () => analyzeFxCompat({ preprocessed: text, mapper, unitName: input.unitName, lineStarts, lexicalIndex }))
    : analyzeFxCompat({ preprocessed: text, mapper, unitName: input.unitName, lineStarts, lexicalIndex });

  const findings = [...numerics, ...portability, ...compute, ...fxCompat];
  // Fill context hashes + snippets now that we have both.
  for (const f of findings) {
    if (!f.contextHash) f.contextHash = contextHash(f.snippet);
  }
  return findings;
}

/** Apply allowlist: matching findings get allowlisted=true (kept for the report, not counted against gates). */
export function applyAllowlist(findings: Finding[], entries: AllowlistEntry[], group: string): { findings: Finding[]; allowlistedCount: number } {
  // Index by group+rule first; most findings then compare only the small set
  // of entries that could match. Entry order and matching semantics are kept.
  const byGroupRule = new Map<string, AllowlistEntry[]>();
  for (const entry of entries) {
    if (entry.group !== group) continue;
    const key = entry.rule;
    const bucket = byGroupRule.get(key);
    if (bucket) bucket.push(entry);
    else byGroupRule.set(key, [entry]);
  }

  let allowlistedCount = 0;
  const out = findings.map((f) => {
    const candidates = byGroupRule.get(f.rule);
    const entry = candidates?.find((e) =>
      (e.file === f.file || e.file === '*' || (e.file !== undefined && (f.file.endsWith('/' + e.file) || f.file.endsWith('\\' + e.file)))) &&
      (e.contextHash === undefined || e.contextHash === '' || e.contextHash === f.contextHash));
    if (entry) {
      allowlistedCount++;
      return { ...f, allowlisted: true };
    }
    return f;
  });
  return { findings: out, allowlistedCount };
}

/**
 * Does the allowlist accept this compiler warning? Mirrors `applyAllowlist`
 * semantics: the entry must belong to the same group, use the
 * `COMPILE-WARNING:<code>` (or wildcard) rule for the diagnostic's code, and,
 * when a file is specified, match the diagnostic's sandbox-relative file by
 * exact or suffix path. Group/file scoping keeps an acceptance for one pack
 * from silencing warnings in every other pack.
 */
export function isCompileWarningAllowlisted(
  entries: AllowlistEntry[],
  group: string,
  code: string | null,
  file: string | null,
): boolean {
  return entries.some(
    (e) => (e.rule === `COMPILE-WARNING:${code ?? ''}` || e.rule === 'COMPILE-WARNING:*')
      && e.group === group
      && (e.file === undefined || e.file === '*' || (file !== null && (file === e.file || file.endsWith('/' + e.file) || file.endsWith('\\' + e.file)))),
  );
}
