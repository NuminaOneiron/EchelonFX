/**
 * Report generation: machine-readable JSON (schema-versioned) and a human
 * Markdown summary. Reports land in reports/history/<runId>/ with a copy (or
 * copy, not symlink, for Windows portability) in reports/latest/<group>/.
 */
import * as path from 'node:path';
import * as fs from 'node:fs';
import { exists, readJson, writeJson, writeText } from './util.ts';
import type { GateResult, ReportRun } from './types.ts';
import type { BaselineCheck } from './metrics.ts';

export function renderMarkdownReport(run: ReportRun, baselineChecks: BaselineCheck[] = []): string {
  const L: string[] = [];
  const passIcon = (s: string) => s === 'pass' ? 'PASS' : s === 'fail' ? 'FAIL' : s === 'skipped' ? 'SKIP' : s.toUpperCase();
  L.push(`# Harness Report — ${run.group}`);
  L.push('');
  L.push(`- **Run:** \`${run.runId}\``);
  L.push(`- **Command:** \`${run.command}\``);
  L.push(`- **Overall:** **${run.overall.toUpperCase()}**`);
  L.push(`- **Started:** ${run.startedAt}`);
  L.push(`- **Finished:** ${run.finishedAt}`);
  L.push('');
  L.push('## Environment');
  L.push('');
  L.push(`| Key | Value |`);
  L.push(`|---|---|`);
  L.push(`| OS | ${run.environment.os} ${run.environment.osVersion} (${run.environment.arch}) |`);
  L.push(`| Runtime | ${run.environment.runtime} ${run.environment.runtimeVersion} |`);
  if (run.environment.cpuModel) L.push(`| CPU | ${run.environment.cpuModel} |`);
  if (run.environment.gpu) L.push(`| GPU (info only) | ${run.environment.gpu} |`);
  L.push(`| reshadefx | ${run.environment.fxc.available ? `${run.environment.fxc.version ?? 'available'}` : 'NOT AVAILABLE'} |`);
  if (run.environment.fxc.backends) {
    L.push(`| Backends | ${Object.entries(run.environment.fxc.backends).map(([k, v]) => `${k}: ${v}`).join(', ')} |`);
  }
  L.push('');
  L.push('## Compilation matrix');
  L.push('');
  const byTarget = new Map<string, { total: number; failed: number; warnings: number }>();
  for (const c of run.compile.runs) {
    const rec = byTarget.get(c.target) ?? { total: 0, failed: 0, warnings: 0 };
    rec.total++;
    if (!c.ok) rec.failed++;
    rec.warnings += c.diagnostics.filter((d) => d.severity === 'warning').length;
    byTarget.set(c.target, rec);
  }
  L.push('| Target | Effects | Failed | Warnings |');
  L.push('|---|---|---|---|');
  for (const [t, rec] of [...byTarget.entries()].sort()) {
    L.push(`| ${t} | ${rec.total} | ${rec.failed} | ${rec.warnings} |`);
  }
  if (run.compile.requiredTargetsFailed.length > 0) {
    L.push('');
    L.push(`> Required targets with failures: **${run.compile.requiredTargetsFailed.join(', ')}**`);
  }
  L.push('');
  if (run.dependencies.missingIncludes.length > 0 || run.dependencies.missingTextures.length > 0) {
    L.push('## Unresolved dependencies');
    L.push('');
    for (const m of run.dependencies.missingIncludes) L.push(`- missing include: ${m}`);
    for (const m of run.dependencies.missingTextures) L.push(`- missing texture: ${m}`);
    L.push('');
  }
  if (run.static.findings.length > 0) {
    L.push(`## Static findings (${run.static.findings.length}, ${run.static.allowlisted} allowlisted)`);
    L.push('');
    L.push('| Severity | Category | Rule | Location | Message |');
    L.push('|---|---|---|---|---|');
    for (const f of run.static.findings.slice(0, 200)) {
      L.push(`| ${f.severity}${f.allowlisted ? ' (allowlisted)' : ''} | ${f.category} | ${f.rule} | ${f.file}:${f.line} | ${f.message.replace(/\|/g, '\\|')} |`);
    }
    if (run.static.findings.length > 200) L.push(`| ... | ... | ... | ... | ${run.static.findings.length - 200} more findings in JSON report |`);
    L.push('');
  }
  if (run.analysisProfile && Object.keys(run.analysisProfile.phases).length > 0) {
    L.push('## Analyzer phase profile');
    L.push('');
    L.push(`Measured analyzer/preprocessing time: ${run.analysisProfile.totalMeasuredMs.toFixed(3)} ms (informational; not a GPU/runtime benchmark).`);
    L.push('');
    L.push('| Phase | Samples | Total ms | Mean ms | Median ms | P90 ms | Max ms |');
    L.push('|---|---:|---:|---:|---:|---:|---:|');
    for (const [name, phase] of Object.entries(run.analysisProfile.phases)) {
      L.push(`| ${name} | ${phase.samples} | ${phase.totalMs.toFixed(3)} | ${phase.meanMs.toFixed(3)} | ${phase.medianMs.toFixed(3)} | ${phase.p90Ms.toFixed(3)} | ${phase.maxMs.toFixed(3)} |`);
    }
    L.push('');
  }
  if (run.perf) {
    L.push('## Static performance model');
    L.push('');
    L.push('| Technique | Passes | Samples/px | Texel fetches/px | ALU weight | Loops (unrolled) | Branches in loops | Max RTs |');
    L.push('|---|---|---|---|---|---|---|---|');
    for (const t of run.perf.techniques) {
      L.push(`| ${t.name} | ${t.passes} | ${t.samplesPerPixel} | ${t.texelFetchesPerPixel} | ${t.aluWeight} | ${t.loops} (${t.unrolledLoops}) | ${t.branchesInLoops} | ${t.maxSimultaneousTargets} |`);
    }
    L.push('');
  }
  if (baselineChecks.length > 0) {
    L.push('## Performance baseline comparison');
    L.push('');
    L.push('| Metric | Baseline | Current | Delta | Verdict | Threshold |');
    L.push('|---|---|---|---|---|---|');
    for (const b of baselineChecks) {
      L.push(`| ${b.metric} | ${Number.isFinite(b.baseline) ? b.baseline : '—'} | ${b.current} | ${Number.isFinite(b.delta) ? b.delta.toFixed(3) : '—'} | ${b.verdict} | ${b.threshold} |`);
    }
    L.push('');
  }
  if (run.stress.length > 0) {
    L.push('## Stress scenarios');
    L.push('');
    L.push('| Scenario | Runs | Result | Failures |');
    L.push('|---|---|---|---|');
    for (const s of run.stress) {
      L.push(`| ${s.scenario} | ${s.runs} | ${s.ok ? 'PASS' : 'FAIL'} | ${s.failures.slice(0, 3).join('; ') || '—'} |`);
    }
    L.push('');
  }
  if (run.permutations?.attempted) {
    L.push('## Generated compile permutations');
    L.push('');
    L.push(`- Targets: ${run.permutations.targets.join(', ')}`);
    L.push(`- Selectors: ${run.permutations.selectors}; selector cases: ${run.permutations.selectorCases} per target; quality/Implementation cases: ${run.permutations.qualityDefineCases} per target across ${run.permutations.qualityLevels} quality levels; total: ${run.permutations.passed}/${run.permutations.total} passed; required: ${run.permutations.requiredPassed}/${run.permutations.requiredTotal}; summed compile time: ${run.permutations.compileMs} ms`);
    L.push('');
    L.push('| Target | Role | Passed | Failed | Total | Compile ms |');
    L.push('|---|---|---:|---:|---:|---:|');
    for (const target of run.permutations.targetResults) {
      L.push(`| ${target.targetName} | ${target.required ? 'Required' : 'Informational'} | ${target.passed} | ${target.total - target.passed} | ${target.total} | ${target.compileMs} |`);
    }
    if (run.permutations.failures.length > 0) {
      L.push('');
      L.push(`- Required-target failures: ${run.permutations.failures.slice(0, 5).join('; ')}`);
    }
    if (run.permutations.informationalFailures.length > 0) {
      L.push('');
      L.push(`- Informational-target failures (non-gating unless --strict): ${run.permutations.informationalFailures.slice(0, 5).join('; ')}`);
    }
    L.push('');
  }
  if (run.visual) {
    L.push('## Visual regression');
    L.push('');
    L.push(`- Result: **${run.visual.ok ? 'PASS' : 'FAIL'}** — ${run.visual.detail}`);
    if (run.visual.metrics) {
      L.push(`- maxDelta: ${run.visual.metrics.maxDelta}, meanAbsDelta: ${run.visual.metrics.meanAbsDelta?.toFixed(6)}, PSNR: ${run.visual.metrics.psnr?.toFixed(2)} dB, over-tolerance: ${(run.visual.metrics.percentOverTolerance * 100)?.toFixed(4)}%`);
      if (run.visual.metrics.perceptualDerivativeMean !== undefined)
        L.push(`- perceptual derivative mean: ${run.visual.metrics.perceptualDerivativeMean.toFixed(6)}, P99: ${run.visual.metrics.perceptualDerivativeP99?.toFixed(6)}`);
    }
    L.push('');
  }
  L.push('## Quality gates');
  L.push('');
  L.push('| Gate | Status | Detail |');
  L.push('|---|---|---|');
  for (const g of run.gates) {
    L.push(`| ${g.gate} | ${passIcon(g.status)} | ${g.detail.replace(/\|/g, '\\|')} |`);
  }
  L.push('');
  if (run.limitations.length > 0) {
    L.push('## Known limitations (this environment)');
    L.push('');
    for (const lim of run.limitations) L.push(`- ${lim}`);
    L.push('');
  }
  if (Object.keys(run.artifacts).length > 0) {
    L.push('## Artifacts');
    L.push('');
    for (const [k, v] of Object.entries(run.artifacts)) L.push(`- ${k}: \`${v}\``);
    L.push('');
  }
  return L.join('\n');
}

export interface ReportPaths {
  historyDir: string;   // reports/history/<runId>
  latestJson: string;   // reports/latest/<group>.json
  latestMd: string;     // reports/latest/<group>.md
}

export function writeReport(
  reportsDir: string,
  run: ReportRun,
  baselineChecks: BaselineCheck[],
  keepRuns: number,
): ReportPaths {
  const historyDir = path.join(reportsDir, 'history', run.runId);
  writeJson(path.join(historyDir, 'report.json'), run);
  writeJson(path.join(historyDir, 'baseline-checks.json'), baselineChecks);
  writeText(path.join(historyDir, 'report.md'), renderMarkdownReport(run, baselineChecks));

  const latestDir = path.join(reportsDir, 'latest');
  const latestJson = path.join(latestDir, `${run.group}.json`);
  const latestMd = path.join(latestDir, `${run.group}.md`);
  // Copy (not symlink) for Windows portability.
  writeJson(latestJson, run);
  writeText(latestMd, renderMarkdownReport(run, baselineChecks));

  // Prune history beyond keepRuns (newest kept).
  try {
    const histRoot = path.join(reportsDir, 'history');
    const entries = fs.readdirSync(histRoot)
      .map((d) => ({ d, mtime: fs.statSync(path.join(histRoot, d)).mtimeMs }))
      .filter((x) => x.d !== run.runId)
      .sort((a, b) => b.mtime - a.mtime);
    for (const old of entries.slice(keepRuns)) {
      fs.rmSync(path.join(histRoot, old.d), { recursive: true, force: true });
    }
  } catch { /* pruning is best-effort */ }

  return { historyDir, latestJson, latestMd };
}
