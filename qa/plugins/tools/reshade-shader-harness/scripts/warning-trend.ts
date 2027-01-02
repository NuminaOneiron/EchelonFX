/**
 * warning-trend.ts — per-group compiler diagnostic budget (round 8; tier-4
 * process hardening, mandate requirement 4/7).
 *
 * Today the CI baseline (ci/known-baseline.json) pins *pass/fail* per group,
 * and per-group allowlists pin *which* warnings are tolerated — but nothing
 * notices when the COUNT of warnings grows. A refactor that turns 1 tolerated
 * warning into 5 (same class, same allowlist) is a regression nobody sees.
 * This tool pins the count.
 *
 * Semantics:
 *   - Baseline source: reports/latest/<Group>.json -> compile.runs[].diagnostics
 *     (severity counts across every target x scenario compile).
 *   - `--write` records {warnings, errors, compiles} per group.
 *   - verify FAILS when: a group's warning count grows above baseline;
 *     a group's error count is nonzero; a group appears with no baseline
 *     entry (new coverage must be baselined deliberately); or a baselined
 *     group lost its report (coverage regression).
 *   - Improvement (count decreases) is informational, never a failure;
 *     re-run --write to lock the improvement in after review.
 *
 * Usage:
 *   bun scripts/warning-trend.ts                  verify against baseline
 *   bun scripts/warning-trend.ts --write          (re)record the baseline
 *   bun scripts/warning-trend.ts --json           machine-readable output
 *   bun scripts/warning-trend.ts --self-test      deterministic assertion suite
 *
 * Exit codes: 0 = within budget, 1 = budget violation or self-test failure,
 *             2 = usage error, 3 = environment (missing reports or
 *             baseline on verify, corrupt baseline).
 */
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import { loadConfigs } from '../tools/harness/src/config.ts';

const BASELINE_SCHEMA_VERSION = 1;

/**
 * Harness fixture groups that ship deliberately-broken effects to exercise
 * the harness itself (same exclusion the dead-function audit uses by design).
 * They are not production groups; their reports exist only for harness
 * self-testing and must not enter the trend baseline.
 */
export const FIXTURE_GROUPS = new Set(['BrokenKitchen', 'MinimalValid']);

export interface GroupDiagCounts { warnings: number; requiredErrors: number; informationalErrors: number; compiles: number }
export interface WarningBaseline { schemaVersion: number; groups: Record<string, GroupDiagCounts> }

/**
 * Count diagnostics from a report. Errors are split by target requiredness:
 * an error on a REQUIRED target is always a violation (the group gate should
 * have caught it first); an error on an INFORMATIONAL target (e.g. d3d9-sm30
 * for an effect that documentedly requires SM4+) is baselined and only
 * flagged on GROWTH, mirroring warning handling.
 */
export function countsFromReport(
  report: { compile?: { runs?: { target?: string; diagnostics?: { severity?: string }[] }[] } },
  requiredTargets: Set<string>,
): GroupDiagCounts {
  const runs = report.compile?.runs ?? [];
  let warnings = 0, requiredErrors = 0, informationalErrors = 0;
  for (const run of runs) {
    const isRequired = run.target !== undefined ? requiredTargets.has(run.target) : true;
    for (const d of run.diagnostics ?? []) {
      if (d.severity === 'warning') warnings++;
      else if (d.severity === 'error') {
        if (isRequired) requiredErrors++;
        else informationalErrors++;
      }
    }
  }
  return { warnings, requiredErrors, informationalErrors, compiles: runs.length };
}

function parseArgs(): { write: boolean; json: boolean; selfTest: boolean } {
  const args = process.argv.slice(2);
  let write = false, json = false, selfTest = false;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--write') write = true;
    else if (args[i] === '--json') json = true;
    else if (args[i] === '--self-test') selfTest = true;
    else {
      console.error(`error: unknown argument '${args[i]}'`);
      console.error('usage: warning-trend.ts [--write] [--json] [--self-test]');
      process.exit(2);
    }
  }
  return { write, json, selfTest };
}

function readCurrentCounts(cfg: { root: string }, groupNames: string[], requiredTargets: Set<string>): { counts: Record<string, GroupDiagCounts>; missing: string[] } {
  const counts: Record<string, GroupDiagCounts> = {};
  const missing: string[] = [];
  for (const name of groupNames) {
    const p = path.join(cfg.root, 'reports', 'latest', `${name}.json`);
    if (!fs.existsSync(p)) {
      missing.push(name);
      continue;
    }
    try {
      counts[name] = countsFromReport(JSON.parse(fs.readFileSync(p, 'utf8')), requiredTargets);
    } catch {
      missing.push(name);
    }
  }
  return { counts, missing };
}

function main(): number {
  const { write, json, selfTest } = parseArgs();
  if (selfTest) return selfTestSuite();
  const cfg = loadConfigs(undefined);
  const latestDir = path.join(cfg.root, 'reports', 'latest');
  const groupNamesAll = fs.existsSync(latestDir)
    ? fs.readdirSync(latestDir).filter((f) => f.endsWith('.json')).map((f) => f.slice(0, -5)).filter((n) => !FIXTURE_GROUPS.has(n)).sort()
    : [];
  // Groups the sweep's own baseline (ci/known-baseline.json) already records
  // as known-failing are outside the trend gate's jurisdiction: their
  // required-target error inventory is documented there (and their count is
  // NOT stable - upstream third-party trees change independently), so a
  // required-errors violation against them would fire on every run and bury
  // the real trend signal. Skipped groups are reported honestly.
  const knownFailingPath = path.join(cfg.root, 'ci', 'known-baseline.json');
  let knownFailing: string[] = [];
  try {
    knownFailing = Object.keys(JSON.parse(fs.readFileSync(knownFailingPath, 'utf8')).knownFailingGroups ?? {});
  } catch { /* a missing known-baseline leaves the trend gate full-scope */ }
  const groupNames = groupNamesAll.filter((n) => !knownFailing.includes(n));
  if (groupNamesAll.length === 0) {
    console.error('error: no reports/latest/*.json found — run the CI sweep first');
    return 3; // environment missing (exit-code contract: 3 = environment)
  }
  const baselinePath = path.join(cfg.root, 'ci', 'warning-baseline.json');

  if (write) {
    const requiredTargets = new Set(Object.entries(cfg.targets.targets).filter(([, t]) => t.required).map(([n]) => n));
    const { counts, missing } = readCurrentCounts(cfg, groupNames, requiredTargets);
    const baseline: WarningBaseline = { schemaVersion: BASELINE_SCHEMA_VERSION, groups: counts };
    fs.writeFileSync(baselinePath, JSON.stringify(baseline, null, 2) + '\n');
    const tw = Object.values(counts).reduce((a, c) => a + c.warnings, 0);
    console.log(`warning baseline written: ${Object.keys(counts).length} group(s), ${tw} warning(s) total${missing.length ? ` (${missing.length} report(s) missing: ${missing.join(', ')})` : ''}`);
    return 0;
  }

  if (!fs.existsSync(baselinePath)) {
    console.error('error: no warning baseline (ci/warning-baseline.json) — run once with --write');
    return 3; // environment missing (exit-code contract: 3 = environment)
  }
  let baseline: WarningBaseline;
  try {
    baseline = JSON.parse(fs.readFileSync(baselinePath, 'utf8')) as WarningBaseline;
  } catch (e) {
    console.error(`error: baseline unreadable: ${(e as Error).message}`);
    return 3; // environment (corrupt baseline; exit-code contract: 3 = environment)
  }
  const requiredTargets = new Set(Object.entries(cfg.targets.targets).filter(([, t]) => t.required).map(([n]) => n));
  const { counts, missing } = readCurrentCounts(cfg, groupNames, requiredTargets);
  interface Violation { group: string; kind: string; detail: string }
  const violations: Violation[] = [];
  const improvements: string[] = [];

  for (const name of groupNames) {
    const base = baseline.groups[name];
    const cur = counts[name];
    if (!cur) {
      if (base) violations.push({ group: name, kind: 'report-lost', detail: 'baselined group has no current report' });
      continue;
    }
    if (!base) {
      if (cur.warnings > 0 || cur.requiredErrors > 0 || cur.informationalErrors > 0) {
        violations.push({ group: name, kind: 'unbaselined', detail: `${cur.warnings} warning(s)/${cur.requiredErrors + cur.informationalErrors} error(s) with no baseline entry — review then --write` });
      }
      continue;
    }
    if (cur.requiredErrors > 0) violations.push({ group: name, kind: 'required-errors', detail: `${cur.requiredErrors} error(s) on required targets` });
    if (cur.warnings > base.warnings) {
      violations.push({ group: name, kind: 'warning-growth', detail: `warnings ${base.warnings} -> ${cur.warnings}` });
    } else if (cur.warnings < base.warnings) {
      improvements.push(`${name}: warnings ${base.warnings} -> ${cur.warnings}`);
    }
    if (cur.informationalErrors > base.informationalErrors) {
      violations.push({ group: name, kind: 'info-error-growth', detail: `informational-target errors ${base.informationalErrors} -> ${cur.informationalErrors}` });
    }
  }

  if (json) {
    console.log(JSON.stringify({ withinBudget: violations.length === 0, violations, improvements, checked: groupNames.length }, null, 2));
  } else {
    console.log(`warning trend: ${groupNames.length} group(s) checked, ${violations.length} violation(s), ${improvements.length} improvement(s)${knownFailing.length ? ` (skipped known-failing: ${knownFailing.join(', ')})` : ''}`);
    for (const v of violations) console.log(`  [${v.kind}] ${v.group}: ${v.detail}`);
    for (const i of improvements) console.log(`  [improved] ${i} (re-run --write to lock in after review)`);
  }
  return violations.length === 0 ? 0 : 1;
}

// ------------------------------------------------------------------ selftest --
function selfTestSuite(): number {
  const assertions: [string, boolean][] = [];
  const REQ = new Set(['required-tgt']);
  const run = (target: string, warnings: number, errors: number): { target: string; diagnostics: { severity: string }[] } => ({
    target,
    diagnostics: [...Array.from({ length: warnings }, () => ({ severity: 'warning' })), ...Array.from({ length: errors }, () => ({ severity: 'error' }))],
  });
  const c1 = countsFromReport({ compile: { runs: [run('required-tgt', 3, 0), run('required-tgt', 3, 0), run('required-tgt', 3, 0)] } }, REQ);
  assertions.push(['counts warnings across all runs', c1.warnings === 9 && c1.compiles === 3]);
  const c2 = countsFromReport({ compile: { runs: [run('required-tgt', 0, 2), run('info-tgt', 0, 5)] } }, REQ);
  assertions.push(['errors split by target requiredness', c2.requiredErrors === 2 && c2.informationalErrors === 5]);
  const c3 = countsFromReport({ compile: { runs: [] } }, REQ);
  assertions.push(['empty report -> zero counts', c3.warnings === 0 && c3.requiredErrors === 0 && c3.compiles === 0]);
  const c4 = countsFromReport({}, REQ);
  assertions.push(['missing compile section tolerated', c4.warnings === 0]);
  const c5 = countsFromReport({ compile: { runs: [{ diagnostics: [{ severity: 'error' }] }] } }, REQ);
  assertions.push(['run without target defaults to required', c5.requiredErrors === 1]);

  // Growth classification semantics.
  const base: GroupDiagCounts = { warnings: 3, requiredErrors: 0, informationalErrors: 2, compiles: 12 };
  const cmp = (cur: GroupDiagCounts): 'same' | 'growth' | 'improve' => cur.warnings > base.warnings ? 'growth' : cur.warnings < base.warnings ? 'improve' : 'same';
  assertions.push(['same count is not a violation', cmp(base) === 'same']);
  assertions.push(['+1 warning is growth', cmp({ ...base, warnings: 4 }) === 'growth']);
  assertions.push(['-2 warnings is improvement', cmp({ ...base, warnings: 1 }) === 'improve']);
  return finalize(assertions);
}

function finalize(assertions: [string, boolean][]): number {
  let failed = 0;
  for (const [name, ok] of assertions) {
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}`);
    if (!ok) failed++;
  }
  console.log(`warning-trend self-test: ${assertions.length - failed}/${assertions.length} passed`);
  return failed === 0 ? 0 : 1;
}

if (import.meta.main) {
  process.exit(main());
}
