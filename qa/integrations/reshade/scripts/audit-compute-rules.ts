/**
 * Whole-tree compute-rule audit driver (plan item H9).
 *
 * Codifies the battle-test methodology used to validate the compute analyzer
 * (plan §7 step 2): discovers every effect, preprocesses it with the default
 * scenario (concurrency 8), runs the full unit analyzer, and prints every
 * PERF-* finding as RULE <tab> file:line <tab> contextHash <tab> snippet.
 *
 * Usage: bun scripts/audit-compute-rules.ts
 * Verified on the production tree (2026-10-11, after the 5th hardening pass):
 * 44 groups, 262 effects, 0 preprocess failures, 14 direct findings — two
 * consecutive runs are byte-identical (deterministic). The 2 mmx_fft fixture
 * footprints appear only in sandbox pipeline runs (see plan §3 fact 5).
 */
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import { loadConfigs } from '../tools/harness/src/config.ts';
import { discoverGroups } from '../tools/harness/src/sandbox.ts';
import { defaultScenario, preprocessEffectFile } from '../tools/harness/src/compile.ts';
import { analyzeUnit } from '../tools/harness/src/analyze/index.ts';

async function mapLimit<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
  const out: R[] = new Array(items.length);
  let next = 0;
  const workers = Array.from({ length: Math.min(limit, items.length) }, async () => {
    while (true) {
      const i = next++;
      if (i >= items.length) return;
      out[i] = await fn(items[i]);
    }
  });
  await Promise.all(workers);
  return out;
}

function collectDirs(base: string, out: string[] = []): string[] {
  if (!fs.existsSync(base)) return out;
  out.push(base);
  for (const e of fs.readdirSync(base, { withFileTypes: true })) {
    if (e.isDirectory()) collectDirs(path.join(base, e.name), out);
  }
  return out;
}

const cfg = loadConfigs();
const groups = discoverGroups(cfg);
const shadersRoot = path.join(cfg.codebaseRoot, 'Shaders');
const jobs: { group: string; file: string; inc: string[] }[] = [];
for (const g of groups) {
  const inc = collectDirs(g.dir);
  if (!inc.includes(shadersRoot)) inc.push(shadersRoot);
  for (const f of g.effectFiles) jobs.push({ group: g.name, file: f, inc });
}
console.log(`groups=${groups.length} effects=${jobs.length}`);

const scenario = defaultScenario(cfg);
const out: string[] = [];
let ppFail = 0;

await mapLimit(jobs, 8, async (j) => {
  // Per-job temp dir under the OS temp root, deleted immediately (principle 2:
  // no temp residue in the tree or on disk — 248 jobs must leave nothing).
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'audit-pp-'));
  try {
    const pp = await preprocessEffectFile(cfg, j.file, j.inc, scenario, path.join(tmpDir, 'pp.fx'));
    if (pp === null) { out.push(`PREPROCESS-FAIL\t${j.group}\t${j.file}`); ppFail++; return; }
    const findings = analyzeUnit({ unitName: path.basename(j.file), preprocessed: pp, scenario: {} as never, scenarioName: 'default' });
    for (const f of findings) {
      if (!f.rule.startsWith('PERF-')) continue;
      out.push(`${f.rule}\t${f.file}:${f.line}\t${f.contextHash}\t${f.snippet.slice(0, 90)}`);
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

out.sort();
for (const l of out) console.log(l);
console.log(`--- PERF findings: ${out.length - ppFail}, preprocess failures: ${ppFail}`);
