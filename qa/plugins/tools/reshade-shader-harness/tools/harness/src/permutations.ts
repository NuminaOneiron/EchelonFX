/**
 * Generated selector and compile-time quality permutation compile lane.
 *
 * ReShade combo uniforms are runtime selectors, not preprocessor symbols. The
 * selector lane therefore rewrites a combo's default in a temporary
 * same-directory source copy and compiles every listed value. Some EchelonFX
 * systems also have a compile-time fallback quality (`EFX_KERNEL_QUALITY`):
 * for those systems, this module additionally compiles every concrete quality
 * define against every Implementation choice while setting the local Quality
 * selector to `Global`. This specifically exercises the fallback path rather
 * than merely compiling a constant that runtime selection cannot reach.
 *
 * All generated sources are temporary and removed in `finally` blocks. The
 * production source tree and the regular compile matrix remain untouched.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { runCompile } from './compile.ts';
import { stripComments } from './fxlang.ts';
import type {
  RuntimeScenario, TargetDef,
  SelectorPermutationResult, SelectorPermutationTargetResult,
} from './types.ts';

export interface QualityDefineConfig {
  /** Preprocessor symbol passed to reshade-fxc as `-D name=value`. */
  name: string;
  /** Concrete define values to compile, in the desired display order. */
  levels: Array<{ value: number; label: string }>;
  /** Local quality-combo label that selects the compile-time fallback. */
  globalItemLabel?: string;
}

export interface SelectorPermutationOptions {
  sandboxShadersRoot: string;
  effects: string[];
  includePaths: string[];
  targetName: string;
  target: TargetDef;
  scenario: RuntimeScenario;
  compilerOutputDir: string;
  timeoutMs: number;
  concurrency: number;
  /** Enable the quality-define × Implementation cross-product for a group. */
  qualityDefine?: QualityDefineConfig;
}

/**
 * Aggregate identical generated cases across independent compiler targets.
 * Per-target case counts must agree or the aggregate is not comparable.
 */
export function aggregateSelectorPermutationResults(
  targetResults: SelectorPermutationTargetResult[],
): SelectorPermutationResult {
  if (targetResults.length === 0) {
    return {
      attempted: false,
      selectors: 0,
      total: 0,
      passed: 0,
      requiredTotal: 0,
      requiredPassed: 0,
      failures: [],
      informationalFailures: [],
      requiredTargets: [],
      informationalTargets: [],
      compileMs: 0,
      selectorCases: 0,
      qualityDefineCases: 0,
      qualityLevels: 0,
      targets: [],
      targetResults: [],
    };
  }

  const first = targetResults[0];
  for (const result of targetResults.slice(1)) {
    if (result.selectors !== first.selectors
        || result.selectorCases !== first.selectorCases
        || result.qualityDefineCases !== first.qualityDefineCases
        || result.qualityLevels !== first.qualityLevels
        || result.total !== first.total) {
      throw new Error(
        `selector permutation plan mismatch: ${first.targetName} has ${first.total} cases, ${result.targetName} has ${result.total}`,
      );
    }
  }

  const configuredRequired = targetResults.filter((result) => result.required);
  const gatingResults = configuredRequired.length > 0 ? configuredRequired : targetResults;
  const informationalResults = configuredRequired.length > 0
    ? targetResults.filter((result) => !result.required)
    : [];

  return {
    attempted: targetResults.some((result) => result.attempted),
    selectors: first.selectors,
    total: targetResults.reduce((sum, result) => sum + result.total, 0),
    passed: targetResults.reduce((sum, result) => sum + result.passed, 0),
    requiredTotal: gatingResults.reduce((sum, result) => sum + result.total, 0),
    requiredPassed: gatingResults.reduce((sum, result) => sum + result.passed, 0),
    failures: gatingResults.flatMap((result) =>
      result.failures.map((failure) => `${result.targetName}: ${failure}`)),
    informationalFailures: informationalResults.flatMap((result) =>
      result.failures.map((failure) => `${result.targetName}: ${failure}`)),
    requiredTargets: gatingResults.map((result) => result.targetName),
    informationalTargets: informationalResults.map((result) => result.targetName),
    compileMs: targetResults.reduce((sum, result) => sum + result.compileMs, 0),
    selectorCases: first.selectorCases,
    qualityDefineCases: first.qualityDefineCases,
    qualityLevels: first.qualityLevels,
    targets: targetResults.map((result) => result.targetName),
    targetResults,
  };
}

interface Selector {
  effectAbs: string;
  effectRel: string;
  name: string;
  items: string[];
  defaultIndex: number;
  defaultValueStart: number;
  defaultValueEnd: number;
  source: string;
}

interface SelectorCase {
  selector: Selector;
  itemIndex: number;
  itemLabel: string;
  variantAbs: string;
  variantRel: string;
}

export interface QualityImplementationSelector {
  name: string;
  items: string[];
}

export interface QualityImplementationOverride {
  name: string;
  index: number;
  label: string;
}

export interface QualityImplementationPlanCase {
  qualityValue: number;
  qualityLabel: string;
  implementationChoices: QualityImplementationOverride[];
  qualityOverride: QualityImplementationOverride | null;
}

const SELECTOR_SUFFIX = /_(?:Quality|RTImplementation|Implementation)$/;
const IMPLEMENTATION_SUFFIX = /_(?:RT)?Implementation$/;

/** Both the primary Implementation and Ray Tracing RTImplementation combos. */
export function isImplementationSelector(name: string): boolean {
  return IMPLEMENTATION_SUFFIX.test(name);
}

/**
 * Pure planner used by the runtime lane and selftests. Each Implementation
 * selector is varied independently while the other selectors retain their
 * source defaults; every selector item is crossed with each quality define.
 * This gives complete per-selector value coverage without multiplying unrelated
 * controls into a potentially explosive full-product matrix. A missing
 * Implementation selector still yields one compile per quality define. When a
 * local Quality selector contains `Global`, its index is overridden in every
 * generated case.
 */
export function buildQualityImplementationPlan(
  levels: Array<{ value: number; label: string }>,
  implementationSelectors: QualityImplementationSelector[],
  qualitySelector?: QualityImplementationSelector,
  globalItemLabel = 'Global',
): QualityImplementationPlanCase[] {
  if (levels.length === 0) return [];
  const implementationCases: Array<QualityImplementationOverride[]> = implementationSelectors.length > 0
    ? implementationSelectors.flatMap((selector) => selector.items.map((label, index) => ([
      { name: selector.name, index, label },
    ])))
    : [[]];

  const globalIndex = qualitySelector?.items.findIndex(
    (item) => item.toLocaleLowerCase() === globalItemLabel.toLocaleLowerCase(),
  ) ?? -1;
  const qualityOverride = globalIndex >= 0 && qualitySelector
    ? { name: qualitySelector.name, index: globalIndex, label: qualitySelector.items[globalIndex] }
    : null;

  return levels.flatMap((level) => implementationCases.map((implementationChoices) => ({
    qualityValue: level.value,
    qualityLabel: level.label,
    implementationChoices,
    qualityOverride,
  })));
}

function statementEnd(text: string, start: number): number {
  let inString = false;
  let escaped = false;
  let inAnnotations = false;
  for (let i = start; i < text.length; i++) {
    const ch = text[i];
    if (inString) {
      if (escaped) escaped = false;
      else if (ch === '\\') escaped = true;
      else if (ch === '"') inString = false;
      continue;
    }
    if (ch === '"') {
      inString = true;
      continue;
    }
    if (ch === '<') {
      inAnnotations = true;
      continue;
    }
    if (ch === '>' && inAnnotations) {
      inAnnotations = false;
      continue;
    }
    if (ch === ';' && !inAnnotations) return i;
  }
  return -1;
}

function splitItems(raw: string): string[] {
  return raw.split(/\\0|\\x00|\u0000/).map((item) => item.trim()).filter((item) => item.length > 0);
}

function scanSelectors(effectAbs: string, effectRel: string): { source: string; selectors: Selector[]; errors: string[] } {
  const source = fs.readFileSync(effectAbs, 'utf8');
  const stripped = stripComments(source);
  const selectors: Selector[] = [];
  const errors: string[] = [];
  const header = /\buniform\s+int\s+([A-Za-z_]\w*)\s*</g;
  for (let match = header.exec(stripped); match; match = header.exec(stripped)) {
    const name = match[1];
    if (!SELECTOR_SUFFIX.test(name)) continue;
    const start = match.index;
    const end = statementEnd(stripped, start);
    if (end < 0) {
      errors.push(`${effectRel}: ${name} has no statement terminator`);
      continue;
    }
    const statement = stripped.slice(start, end + 1);
    if (!/ui_type\s*=\s*"combo"/.test(statement)) continue;
    const itemsMatch = /ui_items\s*=\s*"([^"]*)"/.exec(statement);
    if (!itemsMatch) {
      errors.push(`${effectRel}: ${name} has no ui_items list`);
      continue;
    }
    const items = splitItems(itemsMatch[1]);
    if (items.length < 2) {
      errors.push(`${effectRel}: ${name} must list at least two combo items`);
      continue;
    }
    if (new Set(items).size !== items.length) {
      errors.push(`${effectRel}: ${name} has duplicate combo item labels`);
      continue;
    }
    const defaultMatch = /=\s*(-?\d+)\s*;\s*$/.exec(statement);
    if (!defaultMatch) {
      errors.push(`${effectRel}: ${name} has no integer default`);
      continue;
    }
    const defaultIndex = Number(defaultMatch[1]);
    if (!Number.isInteger(defaultIndex) || defaultIndex < 0 || defaultIndex >= items.length) {
      errors.push(`${effectRel}: ${name} default ${defaultIndex} is outside 0..${items.length - 1}`);
      continue;
    }
    const defaultValueStart = start + defaultMatch.index + defaultMatch[0].indexOf(defaultMatch[1]);
    selectors.push({
      effectAbs,
      effectRel,
      name,
      items,
      defaultIndex,
      defaultValueStart,
      defaultValueEnd: defaultValueStart + defaultMatch[1].length,
      source,
    });
  }
  return { source, selectors, errors };
}

/** Apply non-overlapping selector-default patches without disturbing comments. */
function rewriteSelectorDefaults(
  source: string,
  overrides: Array<{ selector: Selector; index: number }>,
): string {
  const patches = overrides.map(({ selector, index }) => {
    if (!Number.isInteger(index) || index < 0 || index >= selector.items.length) {
      throw new Error(`${selector.name}: override ${index} is outside 0..${selector.items.length - 1}`);
    }
    return { start: selector.defaultValueStart, end: selector.defaultValueEnd, value: String(index), name: selector.name };
  }).sort((a, b) => b.start - a.start);
  let output = source;
  let previousStart = Number.POSITIVE_INFINITY;
  for (const patch of patches) {
    if (patch.end > previousStart) throw new Error(`${patch.name}: overlapping selector default patches`);
    output = output.slice(0, patch.start) + patch.value + output.slice(patch.end);
    previousStart = patch.start;
  }
  return output;
}

async function mapLimit<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
  const results: R[] = new Array(items.length);
  let next = 0;
  const workers = Array.from({ length: Math.max(1, Math.min(limit, items.length)) }, async () => {
    while (true) {
      const index = next++;
      if (index >= items.length) return;
      results[index] = await fn(items[index]);
    }
  });
  await Promise.all(workers);
  return results;
}

export async function runSelectorPermutations(
  cfg: Parameters<typeof runCompile>[0],
  opts: SelectorPermutationOptions,
): Promise<SelectorPermutationTargetResult> {
  const started = Date.now();
  const scanErrors: string[] = [];
  const selectors: Selector[] = [];
  const perEffect = opts.effects.map((effectAbs) => {
    const effectRel = path.relative(opts.sandboxShadersRoot, effectAbs);
    const scanned = scanSelectors(effectAbs, effectRel);
    selectors.push(...scanned.selectors);
    scanErrors.push(...scanned.errors);
    return { effectAbs, effectRel, source: scanned.source, selectors: scanned.selectors };
  });

  let counter = 0;
  const selectorCases: SelectorCase[] = [];
  for (const selector of selectors) {
    for (let i = 0; i < selector.items.length; i++) {
      const variantAbs = path.join(path.dirname(selector.effectAbs), `__efxperm_${process.pid}_${counter++}.fx`);
      selectorCases.push({
        selector,
        itemIndex: i,
        itemLabel: selector.items[i],
        variantAbs,
        variantRel: selector.effectRel.replace(/[^/\\]+$/, path.basename(variantAbs)),
      });
    }
  }

  const qualityCases: Array<{
    effectRel: string;
    source: string;
    overrides: Array<{ selector: Selector; index: number }>;
    variantAbs: string;
    variantRel: string;
    qualityValue: number;
    qualityLabel: string;
    implementationChoices: QualityImplementationOverride[];
  }> = [];
  if (opts.qualityDefine) {
    for (const effect of perEffect) {
      const implementationSelectors = effect.selectors
        .filter((selector) => isImplementationSelector(selector.name))
        .map((selector) => ({ name: selector.name, items: selector.items }));
      const qualitySelector = effect.selectors.find((selector) => selector.name.endsWith('_Quality'));
      const plan = buildQualityImplementationPlan(
        opts.qualityDefine.levels,
        implementationSelectors,
        qualitySelector ? { name: qualitySelector.name, items: qualitySelector.items } : undefined,
        opts.qualityDefine.globalItemLabel,
      );
      const byName = new Map(effect.selectors.map((selector) => [selector.name, selector]));
      for (const item of plan) {
        const overrides: Array<{ selector: Selector; index: number }> = [];
        for (const choice of item.implementationChoices) {
          const selector = byName.get(choice.name);
          if (selector) overrides.push({ selector, index: choice.index });
        }
        if (item.qualityOverride) {
          const selector = byName.get(item.qualityOverride.name);
          if (selector) overrides.push({ selector, index: item.qualityOverride.index });
        }
        const variantAbs = path.join(path.dirname(effect.effectAbs), `__efxperm_${process.pid}_${counter++}.fx`);
        qualityCases.push({
          effectRel: effect.effectRel,
          source: effect.source,
          overrides,
          variantAbs,
          variantRel: effect.effectRel.replace(/[^/\\]+$/, path.basename(variantAbs)),
          qualityValue: item.qualityValue,
          qualityLabel: item.qualityLabel,
          implementationChoices: item.implementationChoices,
        });
      }
    }
  }

  const failures: string[] = [...scanErrors];
  let passed = 0;
  const compileCases = [
    ...selectorCases.map((entry) => ({
      kind: 'selector' as const,
      variantAbs: entry.variantAbs,
      variantRel: entry.variantRel,
      buildSource: () => rewriteSelectorDefaults(entry.selector.source, [{ selector: entry.selector, index: entry.itemIndex }]),
      scenario: opts.scenario,
      scenarioName: `selector:${entry.selector.name}:${entry.itemIndex}`,
      description: `${entry.selector.effectRel} ${entry.selector.name}=${entry.itemIndex} (${entry.itemLabel})`,
    })),
    ...qualityCases.map((entry) => ({
      kind: 'quality' as const,
      variantAbs: entry.variantAbs,
      variantRel: entry.variantRel,
      buildSource: () => rewriteSelectorDefaults(entry.source, entry.overrides),
      scenario: {
        ...opts.scenario,
        defines: { ...(opts.scenario.defines ?? {}), [opts.qualityDefine!.name]: String(entry.qualityValue) },
      },
      scenarioName: `quality-implementation:${entry.qualityLabel}:${entry.implementationChoices.map((choice) => `${choice.name}-${choice.index}`).join(',') || 'default'}`,
      description: `${entry.effectRel} ${opts.qualityDefine!.name}=${entry.qualityValue} (${entry.qualityLabel})${entry.implementationChoices.map((choice) => ` ${choice.name}=${choice.index} (${choice.label})`).join('') || ' default Implementation'}`,
    })),
  ];

  if (compileCases.length > 0) {
    const results = await mapLimit(compileCases, opts.concurrency, async (entry) => {
      try {
        fs.writeFileSync(entry.variantAbs, entry.buildSource(), 'utf8');
        const run = await runCompile(cfg, {
          sandboxShadersRoot: opts.sandboxShadersRoot,
          effectFile: entry.variantRel,
          includePaths: opts.includePaths,
          targetName: opts.targetName,
          target: opts.target,
          scenario: entry.scenario,
          scenarioName: entry.scenarioName,
          compilerOutputDir: opts.compilerOutputDir,
          timeoutMs: opts.timeoutMs,
        });
        if (!run.ok) {
          const reason = run.diagnostics.find((d) => d.severity === 'error')?.message ?? `exit ${run.exitCode ?? '?'}`;
          return { ok: false, failure: `${entry.description}: ${reason}` };
        }
        return { ok: true, failure: '' };
      } catch (error) {
        return { ok: false, failure: `${entry.description}: ${error instanceof Error ? error.message : String(error)}` };
      } finally {
        try { fs.unlinkSync(entry.variantAbs); } catch { /* already removed or never written */ }
      }
    });
    for (const result of results) {
      if (result.ok) passed++;
      else failures.push(result.failure);
    }
  }

  return {
    targetName: opts.targetName,
    required: opts.target.required,
    attempted: true,
    selectors: selectors.length,
    total: compileCases.length,
    passed,
    failures,
    compileMs: Date.now() - started,
    selectorCases: selectorCases.length,
    qualityDefineCases: qualityCases.length,
    qualityLevels: opts.qualityDefine?.levels.length ?? 0,
  };
}
