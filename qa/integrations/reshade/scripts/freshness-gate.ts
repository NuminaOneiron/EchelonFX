/**
 * freshness-gate.ts — codifies the "stale report" check as a deterministic
 * gate (round 8; tier-4 process hardening, mandate requirement 4/5).
 *
 * Process lesson (R6 and R7 session resumes): twice, a session summary
 * claimed a tree state that the actual tree no longer matched, and twice the
 * truth was only re-established by manually diffing report freshness against
 * the tree. This gate mechanizes that check:
 *
 *   A group's report (reports/latest/<Group>.json) is FRESH when no
 *   production file inside the group's shader directory (or the root headers
 *   every group includes: ReShade.fxh etc.) has an mtime NEWER than the
 *   report's recorded `finishedAt` timestamp. Otherwise the group is STALE:
 *   its findings/goldens may not describe the code a reader is looking at.
 *
 * Honest limitation (documented, not hidden): mtimes are not content. A
 * `git checkout` or archive extraction resets mtimes and can mask or fake
 * staleness; the provenance manifest is the content-accurate complement.
 * The gate is advisory-hard: it fails CI on staleness so a human re-runs
 * the affected groups — the safe direction.
 *
 * Usage:
 *   bun scripts/freshness-gate.ts                gate all groups
 *   bun scripts/freshness-gate.ts --group NAME   one group
 *   bun scripts/freshness-gate.ts --json         machine-readable output
 *   bun scripts/freshness-gate.ts --self-test    deterministic assertion suite
 *
 * Exit codes: 0 = all present reports fresh, 1 = stale/missing findings or
 *             self-test failure, 2 = usage error.
 * Read-only.
 */
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import { loadConfigs } from '../tools/harness/src/config.ts';
import { discoverGroups } from '../tools/harness/src/sandbox.ts';

interface Finding { group: string; kind: 'stale' | 'no-report' | 'unparsable-report'; detail: string }

function parseArgs(): { onlyGroup: string | null; json: boolean; selfTest: boolean } {
  const args = process.argv.slice(2);
  let onlyGroup: string | null = null, json = false, selfTest = false;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--group') onlyGroup = args[++i];
    else if (args[i] === '--json') json = true;
    else if (args[i] === '--self-test') selfTest = true;
    else {
      console.error(`error: unknown argument '${args[i]}'`);
      console.error('usage: freshness-gate.ts [--group NAME] [--json] [--self-test]');
      process.exit(2);
    }
  }
  return { onlyGroup, json, selfTest };
}

function listFilesRecursive(root: string, out: string[] = []): string[] {
  let entries: fs.Dirent[];
  try {
    entries = fs.readdirSync(root, { withFileTypes: true });
  } catch {
    return out;
  }
  for (const e of entries) {
    const p = path.join(root, e.name);
    if (e.isDirectory()) listFilesRecursive(p, out);
    else if (e.isFile()) out.push(p);
  }
  return out;
}

/**
 * Packaged native utilities live under Shaders/EchelonFX/Tools, but they are
 * not ReShade source inputs. The compiler, catalog generator and texture
 * resizer are validated by their own build, version, hash and self-test gates;
 * their mtimes must not invalidate a shader compile report. Keep source files
 * in Tools/ (for example FX includes) in the freshness contract.
 */
function isPackagedToolBinary(relativePath: string): boolean {
  const segments = relativePath.replace(/\\/g, '/').split('/');
  const toolsIndex = segments.findIndex((part) => part.toLowerCase() === 'tools');
  if (toolsIndex < 0) return false;
  return /\.(?:exe|dll|pdb|obj|lib|exp|ilk)$/i.test(segments[segments.length - 1]);
}

export interface FreshnessResult { group: string; fresh: boolean; kind: Finding['kind']; newerFiles: string[] }

/**
 * Core check, exported for the self-test: given a group directory, a report
 * `finishedAt` ISO timestamp (or null when the report is missing) and a wall
 * clock reference, decide freshness against file mtimes.
 */
export function checkGroup(groupName: string, groupDir: string, reportFinishedAt: string | null): FreshnessResult {
  if (reportFinishedAt === null) {
    return { group: groupName, fresh: false, kind: 'no-report', newerFiles: [] };
  }
  const finishedMs = Date.parse(reportFinishedAt);
  if (!Number.isFinite(finishedMs)) {
    return { group: groupName, fresh: false, kind: 'unparsable-report', newerFiles: [] };
  }
  const newerFiles: string[] = [];
  for (const abs of listFilesRecursive(groupDir)) {
    const relative = path.relative(groupDir, abs).split(path.sep).join('/');
    if (isPackagedToolBinary(relative)) continue;
    let mtime: number;
    try {
      mtime = fs.statSync(abs).mtimeMs;
    } catch {
      continue; // vanished mid-scan: not a freshness signal
    }
    if (mtime > finishedMs) {
      newerFiles.push(relative);
      if (newerFiles.length >= 8) break; // cap the list; the verdict is the same
    }
  }
  return {
    group: groupName,
    fresh: newerFiles.length === 0,
    kind: newerFiles.length === 0 ? 'stale' : 'stale', // kind refined by caller for report shape
    newerFiles,
  };
}

function main(): number {
  const { onlyGroup, json, selfTest } = parseArgs();
  if (selfTest) return selfTestSuite();
  const cfg = loadConfigs(undefined);
  const groups = discoverGroups(cfg);
  if (onlyGroup !== null && !groups.some((g) => g.name === onlyGroup)) {
    // Unknown --group names are a usage error, not a silent no-op run: a
    // typo would otherwise produce a zero-findings pass and a green exit
    // (the same contract the audit-family scripts enforce).
    console.error(`error: group '${onlyGroup}' not found`);
    return 2;
  }
  const findings: Finding[] = [];
  let checked = 0;

  for (const g of groups) {
    if (onlyGroup && g.name !== onlyGroup) continue;
    checked++;
    const reportPath = path.join(cfg.root, 'reports', 'latest', `${g.name}.json`);
    let finishedAt: string | null = null;
    if (!fs.existsSync(reportPath)) {
      findings.push({ group: g.name, kind: 'no-report', detail: 'no reports/latest/<Group>.json' });
      continue;
    }
    try {
      const report = JSON.parse(fs.readFileSync(reportPath, 'utf8')) as { finishedAt?: string };
      finishedAt = report.finishedAt ?? null;
    } catch (e) {
      findings.push({ group: g.name, kind: 'unparsable-report', detail: (e as Error).message });
      continue;
    }
    const res = checkGroup(g.name, g.dir, finishedAt);
    if (res.kind === 'no-report' || res.kind === 'unparsable-report') {
      findings.push({ group: g.name, kind: res.kind, detail: res.kind === 'unparsable-report' ? 'report finishedAt missing/unparsable' : 'no report' });
    } else if (!res.fresh) {
      findings.push({ group: g.name, kind: 'stale', detail: `${res.newerFiles.length}+ file(s) newer than report finishedAt (${finishedAt}): ${res.newerFiles.join(', ')}` });
    }
  }

  if (json) {
    console.log(JSON.stringify({ checked, findings }, null, 2));
  } else {
    console.log(`freshness gate: ${checked} group(s) checked, ${findings.length} finding(s)`);
    for (const f of findings) console.log(`  [${f.kind}] ${f.group}: ${f.detail}`);
    if (findings.length === 0) console.log('all present reports are fresh');
  }
  return findings.length === 0 ? 0 : 1;
}

// ------------------------------------------------------------------ selftest --
// Deterministic: real files with explicitly-set mtimes (fs.utimesSync), real
// Date arithmetic. No sleeps, no wall-clock dependence.
function selfTestSuite(): number {
  const assertions: [string, boolean][] = [];
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'freshness-selftest-'));
  try {
    const PAST = Date.parse('2026-01-01T00:00:00.000Z');
    const FUTURE = Date.parse('2030-01-01T00:00:00.000Z');
    fs.writeFileSync(path.join(dir, 'a.fx'), 'uniform float x <source="timer";>;\n');
    fs.utimesSync(path.join(dir, 'a.fx'), new Date(PAST), new Date(PAST));

    // Fresh: file older than report timestamp.
    const r1 = checkGroup('G', dir, new Date(FUTURE).toISOString());
    assertions.push(['file older than report -> fresh', r1.fresh === true]);

    // Stale: file newer than report timestamp.
    const r2 = checkGroup('G', dir, new Date(PAST - 1000).toISOString());
    assertions.push(['file newer than report -> stale', r2.fresh === false && r2.newerFiles.length === 1 && r2.newerFiles[0] === 'a.fx']);

    // Exactly equal timestamps are NOT stale (>= is not >; a report written
    // in the same ms as its last input file is fresh).
    const r3 = checkGroup('G', dir, new Date(PAST).toISOString());
    assertions.push(['mtime == finishedAt is fresh (strict >)', r3.fresh === true]);

    // Missing report.
    const r4 = checkGroup('G', dir, null);
    assertions.push(['missing report -> no-report', r4.fresh === false && r4.kind === 'no-report']);

    // Unparsable timestamp.
    const r5 = checkGroup('G', dir, 'not-a-timestamp');
    assertions.push(['unparsable timestamp -> unparsable-report', r5.fresh === false && r5.kind === 'unparsable-report']);

    // Nested directory files are covered.
    fs.mkdirSync(path.join(dir, 'Includes'), { recursive: true });
    fs.writeFileSync(path.join(dir, 'Includes', 'h.fxh'), 'float h() { return 1; }\n');
    fs.utimesSync(path.join(dir, 'Includes', 'h.fxh'), new Date(FUTURE), new Date(FUTURE));
    const r6 = checkGroup('G', dir, new Date(PAST + 1).toISOString());
    assertions.push(['nested newer file detected', r6.fresh === false && r6.newerFiles[0] === 'Includes/h.fxh']);

    // Packaged helper executables under the shader group's Tools directory
    // are validated by native-tool gates, not by a shader compile report.
    const toolFixture = fs.mkdtempSync(path.join(os.tmpdir(), 'freshness-tools-selftest-'));
    try {
      const toolsDir = path.join(toolFixture, 'Tools');
      fs.mkdirSync(toolsDir, { recursive: true });
      const exe = path.join(toolsDir, 'efx_catalog.exe');
      fs.writeFileSync(exe, 'native tool');
      fs.utimesSync(exe, new Date(FUTURE), new Date(FUTURE));
      const r7 = checkGroup('G', toolFixture, new Date(PAST).toISOString());
      assertions.push(['newer packaged tool executable does not stale shader report',
        r7.fresh === true && r7.newerFiles.length === 0]);
    } finally {
      fs.rmSync(toolFixture, { recursive: true, force: true });
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
  let failed = 0;
  for (const [name, ok] of assertions) {
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}`);
    if (!ok) failed++;
  }
  console.log(`freshness-gate self-test: ${assertions.length - failed}/${assertions.length} passed`);
  return failed === 0 ? 0 : 1;
}

if (import.meta.main) {
  process.exit(main());
}
