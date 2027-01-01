/**
 * Quality gate evaluation. The gate set and its status logic are implemented
 * here (single source of truth); config/quality-gates.json is the descriptive
 * catalog they are documented against and is intentionally not loaded at
 * runtime. Gates are evaluated from the collected run results and never
 * pretend a skipped gate passed.
 */
import type { GateResult, ReportRun } from './types.ts';

export function evaluateGates(input: {
  requiredTargetsFailed: string[];
  informationalTargetsFailed: string[];
  newWarnings: number;
  missingIncludes: string[];
  missingTextures: string[];
  criticalFindings: number;         // severity=error static findings (not allowlisted)
  portabilityFindingsForRequired: number;
  semanticCriticalFindings: number;
  uncoveredHeaders: string[];       // headers under the group dir not reachable from the validated entry set
  goldenMatch: 'match' | 'changed' | 'baseline-created' | 'no-baseline';
  perfVerdict: 'pass' | 'fail' | 'baseline-created' | 'no-baseline';
  selectorPermutations: ReportRun['permutations'];
  stressAttempted: boolean;        // false when the pipeline stage did not run (validate/test/benchmark)
  stressFailures: string[];
  visual: { attempted: boolean; ok: boolean };
  reportWritten: boolean;
  strict: boolean;
}): GateResult[] {
  const gates: GateResult[] = [];

  const add = (gate: string, required: boolean, status: GateResult['status'], detail: string, counts?: Record<string, number>) => {
    gates.push({ gate, status, detail, counts });
    if (required && status === 'skipped') {
      // required gates may not be skipped; the caller decides whether --force applies
    }
  };

  add('compile.requiredTargets', true,
    input.requiredTargetsFailed.length === 0 ? 'pass' : 'fail',
    input.requiredTargetsFailed.length === 0
      ? 'All required targets compiled cleanly for every effect.'
      : `Failed required targets: ${input.requiredTargetsFailed.join(', ')}`,
    { failed: input.requiredTargetsFailed.length });

  add('compile.informationalTargets', false,
    input.informationalTargetsFailed.length === 0 || input.strict ? (input.informationalTargetsFailed.length === 0 ? 'pass' : 'fail') : 'pass',
    input.informationalTargetsFailed.length === 0
      ? 'All informational targets compiled cleanly.'
      : `Informational target failures (reported, non-gating${input.strict ? ', escalated by --strict' : ''}): ${input.informationalTargetsFailed.join(', ')}`,
    { failed: input.informationalTargetsFailed.length });

  add('compile.noNewWarnings', true,
    input.newWarnings === 0 ? 'pass' : 'fail',
    input.newWarnings === 0 ? 'No unallowlisted compiler warnings.' : `${input.newWarnings} unallowlisted compiler warning(s).`,
    { warnings: input.newWarnings });

  const perm = input.selectorPermutations;
  const informationalPermutationFailures = perm?.informationalFailures.length ?? 0;
  const permutationRequiredPass = Boolean(perm
    && perm.failures.length === 0
    && perm.requiredPassed === perm.requiredTotal
    && (!input.strict || informationalPermutationFailures === 0));
  add('permutation.selectors', true,
    !perm || !perm.attempted ? 'skipped' : permutationRequiredPass ? 'pass' : 'fail',
    !perm || !perm.attempted
      ? 'Selector permutations not run in this pipeline (validate/test run them).'
      : permutationRequiredPass
        ? `All ${perm.requiredTotal} selector and quality/Implementation cases compiled on required target(s) [${perm.requiredTargets.join(', ')}] (${perm.selectors} selectors; ${perm.qualityDefineCases} quality/Implementation cases per target).${informationalPermutationFailures > 0 ? ` Informational targets reported ${informationalPermutationFailures} failure(s).` : ''}`
        : `Required selector permutation failures: ${perm.failures.slice(0, 10).join('; ')}${input.strict && informationalPermutationFailures > 0 ? `; informational target failures escalated by --strict: ${perm.informationalFailures.slice(0, 5).join('; ')}` : ''}`,
    {
      selectors: perm?.selectors ?? 0,
      total: perm?.total ?? 0,
      passed: perm?.passed ?? 0,
      requiredTotal: perm?.requiredTotal ?? 0,
      requiredPassed: perm?.requiredPassed ?? 0,
      selectorCases: perm?.selectorCases ?? 0,
      qualityDefineCases: perm?.qualityDefineCases ?? 0,
      failures: perm?.failures.length ?? 0,
      informationalFailures: informationalPermutationFailures,
    });

  const missingDeps = input.missingIncludes.length + input.missingTextures.length;
  add('dependencies.resolved', true,
    missingDeps === 0 ? 'pass' : 'fail',
    missingDeps === 0 ? 'All includes and texture sources resolved.' : `Unresolved dependencies: ${[...input.missingIncludes, ...input.missingTextures].slice(0, 10).join('; ')}`,
    { missingIncludes: input.missingIncludes.length, missingTextures: input.missingTextures.length });

  add('static.numerics', true,
    input.criticalFindings === 0 ? 'pass' : 'fail',
    input.criticalFindings === 0 ? 'No critical numeric hazards.' : `${input.criticalFindings} critical numeric hazard(s).`,
    { critical: input.criticalFindings });

  add('static.portability', true,
    input.portabilityFindingsForRequired === 0 ? 'pass' : 'fail',
    input.portabilityFindingsForRequired === 0 ? 'No portability violations for required targets.' : `${input.portabilityFindingsForRequired} portability violation(s) affecting required targets.`,
    { violations: input.portabilityFindingsForRequired });

  add('static.semantics', true,
    input.semanticCriticalFindings === 0 ? 'pass' : 'fail',
    input.semanticCriticalFindings === 0 ? 'No semantic/structural defects.' : `${input.semanticCriticalFindings} semantic defect(s).`,
    { critical: input.semanticCriticalFindings });

  add('coverage.headers', true,
    input.uncoveredHeaders.length === 0 ? 'pass' : 'fail',
    input.uncoveredHeaders.length === 0
      ? 'Every header under the group directory is reachable from the validated effect set (production effects and header-harness fixtures).'
      : `Headers not covered by any validated effect or harness fixture: ${input.uncoveredHeaders.slice(0, 10).join(', ')}${input.uncoveredHeaders.length > 10 ? ` (+${input.uncoveredHeaders.length - 10} more)` : ''}`,
    { uncovered: input.uncoveredHeaders.length });

  switch (input.goldenMatch) {
    case 'match': add('regression.goldens', true, 'pass', 'Golden snapshots match.'); break;
    case 'baseline-created': add('regression.goldens', true, 'baseline-created', 'No baseline existed; a new golden baseline was recorded (re-run to validate against it).'); break;
    case 'no-baseline': add('regression.goldens', true, 'skipped', 'No golden baseline present (run `harness test` to create one).'); break;
    case 'changed': add('regression.goldens', true, 'fail', 'Golden snapshot changed for metrics or symbol structure without a corresponding baseline update.'); break;
  }

  switch (input.perfVerdict) {
    case 'pass': add('performance.thresholds', true, 'pass', 'Static performance metrics within thresholds.'); break;
    case 'baseline-created': add('performance.thresholds', true, 'baseline-created', 'No performance baseline existed; a new baseline was recorded.'); break;
    case 'no-baseline': add('performance.thresholds', true, 'skipped', 'No performance baseline present.'); break;
    case 'fail': add('performance.thresholds', true, 'fail', 'Performance regression beyond configured thresholds.'); break;
  }

  // Honesty: a pipeline that did not run the stress stage must not claim it
  // passed. Report skipped with the command that provides coverage.
  add('stress.scenarios', true,
    !input.stressAttempted ? 'skipped'
      : input.stressFailures.length === 0 ? 'pass' : 'fail',
    !input.stressAttempted ? 'Stress scenarios not run in this pipeline (run `harness stress` for permutation coverage).'
      : input.stressFailures.length === 0 ? 'All stress scenarios passed.' : `Stress failures: ${input.stressFailures.slice(0, 10).join('; ')}`,
    { failures: input.stressFailures.length });

  if (input.visual.attempted) {
    add('visual.tolerance', false, input.visual.ok ? 'pass' : 'fail', input.visual.ok ? 'Visual comparison within tolerance.' : 'Visual comparison exceeded tolerance.');
  } else {
    add('visual.tolerance', false, 'skipped', 'No capture pairs supplied for this group (visual validation requires externally captured renders).');
  }

  add('report.complete', true,
    input.reportWritten ? 'pass' : 'fail',
    input.reportWritten ? 'Complete report written with configuration, environment, results and limitations.' : 'Report was not written.');

  return gates;
}

// (gatesPass was removed: a dead duplicate of the enforced waiver logic that
// promote.ts implements inline in buildPromotionPackage — that inline path is
// the single source of truth for promotion gating and waivers.)
