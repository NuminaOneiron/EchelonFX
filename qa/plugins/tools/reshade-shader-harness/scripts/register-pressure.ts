/**
 * register-pressure.ts — conservative codegen-budget estimator (round 8;
 * tier 2, mandate requirement 2/7). ADVISORY: findings never gate.
 *
 * The vendored FX compiler proves semantic validity; it cannot see
 * driver-backend resource limits. Two budget classes cause real-world
 * "compiles in the harness, fails in the game" failures:
 *
 *   scalar-temp-estimate — per entry point (including its call closure),
 *     the sum of declared local scalar slots (float=1, float2=2, ...,
 *     int4x4=16). A rough UPPER BOUND on temporary register pressure; the
 *     SM4/SM5 practical guideline is ~4096 scalar temporaries per stage.
 *   unroll-budget      — [unroll]-attributed (or constant-trip) loops:
 *     trip count × body statement weight. Huge unrolls explode code size
 *     and compile times on real drivers (D3D11's unroll ceiling is 32768
 *     but practical limits bite far earlier).
 *
 * Both numbers are ESTIMATES with documented, deterministic heuristics —
 * they rank entry points by pressure so a human can review the top ones;
 * they are not codegen. Files with parser derailment contribute nothing
 * (same suppress as every raw-parse audit).
 *
 * Usage:
 *   bun scripts/register-pressure.ts                 advisory report (exit 0)
 *   bun scripts/register-pressure.ts --group NAME    one group
 *   bun scripts/register-pressure.ts --strict        exit 1 above thresholds
 *   bun scripts/register-pressure.ts --json          machine-readable output
 *   bun scripts/register-pressure.ts --self-test     deterministic assertion suite
 *
 * Exit codes: 0 = report complete (or --strict within thresholds),
 *             1 = --strict exceeded or self-test failure, 2 = usage.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { loadConfigs } from '../tools/harness/src/config.ts';
import { discoverGroups } from '../tools/harness/src/sandbox.ts';
import { stripComments, parseModule } from '../tools/harness/src/fxlang.ts';
import type { FxModule } from '../tools/harness/src/types.ts';

export interface PressureEntry {
  group: string;
  file: string;
  entryPoint: string;
  scalarTempEstimate: number;
  unrollBudgetMax: number;
}

function parseArgs(): { onlyGroup: string | null; json: boolean; strict: boolean; selfTest: boolean } {
  const args = process.argv.slice(2);
  let onlyGroup: string | null = null, json = false, strict = false, selfTest = false;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--group') onlyGroup = args[++i];
    else if (args[i] === '--json') json = true;
    else if (args[i] === '--strict') strict = true;
    else if (args[i] === '--self-test') selfTest = true;
    else {
      console.error(`error: unknown argument '${args[i]}'`);
      console.error('usage: register-pressure.ts [--group NAME] [--strict] [--json] [--self-test]');
      process.exit(2);
    }
  }
  return { onlyGroup, json, strict, selfTest };
}

const SCALAR_WIDTH: Record<string, number> = {
  bool: 1, float: 1, int: 1, uint: 1, half: 1, double: 1,
  float1: 1, int1: 1, uint1: 1,
  float2: 2, int2: 2, uint2: 2, half2: 2,
  float3: 3, int3: 3, uint3: 3, half3: 3,
  float4: 4, int4: 4, uint4: 4, half4: 4,
  float2x2: 4, float3x3: 9, float4x4: 16, int4x4: 16,
};

export function scalarWidth(type: string): number {
  return SCALAR_WIDTH[type] ?? 1;
}

/** Sum of local scalar slots in one function body (declarations only). */
export function localScalarSlots(body: string): number {
  let sum = 0;
  for (const m of body.matchAll(/\b(?:static\s+)?(?:const\s+)?(float\d?(?:x\d)?|int\d?|uint\d?|half\d?|double|bool\d?|float[234]x[234]|int4x4)\s+([A-Za-z_]\w*)\s*(\[\s*\d+\s*\])?\s*[=;,[)]/g)) {
    const w = scalarWidth(m[1]) * (m[3] ? Number.parseInt(/\d+/.exec(m[3])![0], 10) : 1);
    sum += w;
  }
  return sum;
}

/** Max unroll footprint: trip x body weight over constant-trip loops. */
export function unrollBudget(body: string): number {
  let max = 0;
  for (const lm of body.matchAll(/(?:\[unroll\]\s*)?for\s*\(\s*(?:int|uint)\s+[A-Za-z_]\w*\s*=\s*\d+\s*;\s*[A-Za-z_]\w*\s*<\s*(\d+)\s*;/g)) {
    const trip = Number.parseInt(lm[1], 10);
    const headerEnd = lm.index + lm[0].length;
    const closeParen = body.indexOf(')', headerEnd);
    if (closeParen < 0) continue;
    let i = closeParen + 1;
    while (i < body.length && /\s/.test(body[i])) i++; // skip ws before '{'
    let blockEnd = body.indexOf(';', i) + 1 || i;
    if (body[i] === '{') {
      let depth = 0;
      for (; i < body.length; i++) {
        if (body[i] === '{') depth++;
        else if (body[i] === '}') { depth--; if (depth === 0) { blockEnd = i + 1; break; } }
      }
    }
    const block = body.slice(closeParen + 1, blockEnd);
    const stmtWeight = (block.match(/;/g) || []).length;
    const hasBreak = /\bbreak\b/.test(block);
    max = Math.max(max, trip * stmtWeight * (hasBreak ? 0.5 : 1));
  }
  return Math.round(max);
}

interface FuncInfo { name: string; body: string }

export function entryPointPressure(group: string, rel: string, mod: FxModule, stripped: string): PressureEntry[] {
  const bodies = new Map<string, string>();
  for (const f of mod.functions) bodies.set(f.name, stripped.slice(f.bodyStart, f.bodyEnd));
  const entries: PressureEntry[] = [];
  for (const tech of mod.techniques) {
    for (const pass of tech.passes) {
      for (const ep of pass.entryPoints) {
        if (bodies.has(ep.name)) entries.push(closure(group, rel, ep.name, mod, bodies, new Set()));
      }
    }
  }
  return entries;
}

function closure(group: string, rel: string, root: string, mod: FxModule, bodies: Map<string, string>, visited: Set<string>): PressureEntry {
  let scalar = 0, unroll = 0;
  const stack = [root];
  while (stack.length > 0) {
    const name = stack.pop()!;
    if (visited.has(name)) continue;
    visited.add(name);
    const body = bodies.get(name);
    if (body === undefined) continue;
    scalar += localScalarSlots(body);
    unroll = Math.max(unroll, unrollBudget(body));
    for (const c of body.matchAll(/\b([A-Za-z_]\w*)\s*\(/g)) {
      if (c[1] !== name && bodies.has(c[1]) && !visited.has(c[1])) stack.push(c[1]);
    }
  }
  return { group, file: rel, entryPoint: root, scalarTempEstimate: scalar, unrollBudgetMax: unroll };
}

function groupDefFiles(groupDir: string): string[] {
  const out: string[] = [];
  const walk = (root: string): void => {
    let entries: fs.Dirent[];
    try {
      entries = fs.readdirSync(root, { withFileTypes: true });
    } catch {
      return;
    }
    for (const e of entries) {
      const p = path.join(root, e.name);
      if (e.isDirectory()) walk(p);
      else if (e.isFile() && /\.(fx|fxh|h)$/.test(e.name)) out.push(p);
    }
  };
  walk(groupDir);
  return out.sort();
}

const SCALAR_THRESHOLD = 4096;
const UNROLL_THRESHOLD = 2048;

function main(): number {
  const { onlyGroup, json, strict, selfTest } = parseArgs();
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
  const entries: PressureEntry[] = [];

  for (const g of groups) {
    if (g.name === '_root' || (onlyGroup && g.name !== onlyGroup)) continue;
    for (const abs of groupDefFiles(g.dir)) {
      const rel = path.relative(cfg.shadersRoot, abs).split(path.sep).join('/');
      let text: string;
      try {
        text = fs.readFileSync(abs, 'utf8');
      } catch {
        continue;
      }
      const stripped = stripComments(text);
      let mod;
      try {
        mod = parseModule(text, rel);
      } catch {
        continue;
      }
      const occ = (stripped.match(/\btechnique\b/g) || []).length;
      if (mod.techniques.length < occ) continue; // derailment suppress
      entries.push(...entryPointPressure(g.name, rel, mod, stripped));
    }
  }

  entries.sort((a, b) => b.scalarTempEstimate - a.scalarTempEstimate || b.unrollBudgetMax - a.unrollBudgetMax || a.group.localeCompare(b.group));
  const over = entries.filter((e) => e.scalarTempEstimate > SCALAR_THRESHOLD || e.unrollBudgetMax > UNROLL_THRESHOLD);

  if (json) {
    console.log(JSON.stringify({ entries: entries.slice(0, 50), overThreshold: over, thresholds: { scalar: SCALAR_THRESHOLD, unroll: UNROLL_THRESHOLD } }, null, 2));
  } else {
    console.log(`register pressure (advisory estimates): ${entries.length} entry point(s) analyzed, ${over.length} over threshold`);
    for (const e of over) console.log(`  [over] [${e.group}] ${e.file} ${e.entryPoint}: scalar≈${e.scalarTempEstimate} (>${SCALAR_THRESHOLD}), unroll=${e.unrollBudgetMax} (>${UNROLL_THRESHOLD})`);
    console.log('  top 5 by scalar estimate:');
    for (const e of entries.slice(0, 5)) console.log(`    [${e.group}] ${e.file} ${e.entryPoint}: scalar≈${e.scalarTempEstimate}, unroll=${e.unrollBudgetMax}`);
    console.log('  estimates only — not codegen; see LIMITATIONS.md');
  }
  return strict && over.length > 0 ? 1 : 0;
}

// ------------------------------------------------------------------ selftest --
function selfTestSuite(): number {
  const assertions: [string, boolean][] = [];
  assertions.push(['float = 1 slot', localScalarSlots('float a = 0;') === 1]);
  assertions.push(['float4 = 4 slots', localScalarSlots('float4 v = 0;') === 4]);
  assertions.push(['float4x4 = 16 slots', localScalarSlots('float4x4 m;') === 16]);
  assertions.push(['array multiplies', localScalarSlots('float3 taps[8];') === 24]);
  assertions.push(['non-decl text ignored', localScalarSlots('return float4(0,0,0,0);') === 0]);

  const u1 = unrollBudget('float f() { float s = 0; [unroll] for (int i = 0; i < 100; i++) { s += T[i]; s *= 2; } return s; }');
  assertions.push(['unroll trip 100 x 2 stmts = 200', u1 === 200]);
  const u2 = unrollBudget('float f() { float s = 0; for (int i = 0; i < 4; i++) s += T[i]; return s; }');
  assertions.push(['plain constant-trip loop counted', u2 === 4]);

  const parse = (src: string): PressureEntry[] => {
    const stripped = stripComments(src);
    const mod = parseModule(src, 't.fx');
    return entryPointPressure('G', 't.fx', mod, stripped);
  };
  const p1 = parse('float4 PS(float4 v : SV_Position, float2 tc : TexCoord) : SV_Target { float4 a = 0; float b = 1; return a * b; }\ntechnique T < ui_label = "T"; > { pass { VertexShader = PostProcessVS; PixelShader = PS; } }');
  assertions.push(['entry point closure counted', p1.length === 1 && p1[0].scalarTempEstimate === 5]);
  const p2 = parse('float helper(float x) { float3 t = x; return t.x; }\nfloat4 PS(float4 v : SV_Position, float2 tc : TexCoord) : SV_Target { float2 q = tc; return float4(helper(q.x), 0, 0, 1); }\ntechnique T < ui_label = "T"; > { pass { VertexShader = PostProcessVS; PixelShader = PS; } }');
  assertions.push(['call closure includes callee locals (2 + 3 = 5)', p2.length === 1 && p2[0].scalarTempEstimate === 5]);
  return finalize(assertions);
}

function finalize(assertions: [string, boolean][]): number {
  let failed = 0;
  for (const [name, ok] of assertions) {
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}`);
    if (!ok) failed++;
  }
  console.log(`register-pressure self-test: ${assertions.length - failed}/${assertions.length} passed`);
  return failed === 0 ? 0 : 1;
}

if (import.meta.main) {
  process.exit(main());
}
