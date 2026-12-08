/**
 * array-bounds.ts — constant-index out-of-bounds analyzer (round 8; tier 2,
 * mandate requirement 1/5/7).
 *
 * Out-of-bounds array indexing in FX is UB or a silent clamp depending on
 * the backend — either way it is a defect when the index is provably out of
 * range at compile time. This tool reports only ZERO-ambiguity cases:
 *   literal-oob   — `arr[<int literal>]` where the literal >= declared size
 *   loop-oob      — a constant-trip `for (int i = 0; i < K; ...)` whose body
 *                   indexes a smaller array with `name[i]` (or name[i+c])
 * Declarations with unknown size (dynamic/uniform-sized) are skipped, as are
 * variable indices — the tool never fabricates.
 *
 * Usage:
 *   bun scripts/array-bounds.ts                gate the whole tree
 *   bun scripts/array-bounds.ts --group NAME   one group
 *   bun scripts/array-bounds.ts --json         machine-readable output
 *   bun scripts/array-bounds.ts --self-test    deterministic assertion suite
 *
 * Exit codes: 0 = no findings, 1 = findings or self-test failure, 2 = usage.
 * Read-only.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { loadConfigs } from '../tools/harness/src/config.ts';
import { discoverGroups } from '../tools/harness/src/sandbox.ts';
import { stripComments, parseModule } from '../tools/harness/src/fxlang.ts';
import type { FxFunction } from '../tools/harness/src/types.ts';

export interface BoundsFinding {
  group: string;
  file: string;
  line: number;
  array: string;
  kind: 'literal-oob' | 'loop-oob';
  detail: string;
}

function parseArgs(): { onlyGroup: string | null; json: boolean; selfTest: boolean } {
  const args = process.argv.slice(2);
  let onlyGroup: string | null = null, json = false, selfTest = false;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--group') onlyGroup = args[++i];
    else if (args[i] === '--json') json = true;
    else if (args[i] === '--self-test') selfTest = true;
    else {
      console.error(`error: unknown argument '${args[i]}'`);
      console.error('usage: array-bounds.ts [--group NAME] [--json] [--self-test]');
      process.exit(2);
    }
  }
  return { onlyGroup, json, selfTest };
}

/** Numeric array declarations with spans: name -> [{size, line, start, end}].
 *  Declarations are collected per FILE (file-scope statics and locals alike);
 *  consumers use the max size per name within the relevant scope so that
 *  same-name locals in different #if branches never fabricate findings. */
export function collectArrays(stripped: string, rel: string): Map<string, { size: number; line: number; start: number; end: number }[]> {
  const out = new Map<string, { size: number; line: number; start: number; end: number }[]>();
  // The type token is captured and keyword-filtered: an access `return W[4]`
  // must not register as a declaration (type token 'return') — round-8
  // battle-test fix (a lookbehind cannot work: the type token is INSIDE the
  // match, so what precedes it is just the brace).
  const re = /(?:static\s+)?(?:const\s+)?([A-Za-z_]\w*)\s+([A-Za-z_]\w*)\s*\[\s*(\d+)\s*\]/g;
  const TYPE_KEYWORDS = new Set(['return', 'else', 'case', 'sizeof', 'throw', 'break', 'continue', 'goto', 'if', 'for', 'while', 'switch', 'do']);
  for (const m of stripped.matchAll(re)) {
    if (TYPE_KEYWORDS.has(m[1])) continue;
    const line = 1 + (stripped.slice(0, m.index).match(/\n/g) || []).length;
    const name = m[2], size = Number.parseInt(m[3], 10);
    if (!Number.isFinite(size)) continue;
    const start = m.index, end = m.index + m[0].length;
    if (!out.has(name)) out.set(name, []);
    out.get(name)!.push({ size, line, start, end });
  }
  return out;
}

/** Audit one function body against the array table. Exported for self-test. */
export function auditBody(group: string, rel: string, fn: FxFunction, body: string, bodyStart: number, arrays: Map<string, { size: number; line: number; start: number; end: number }[]>, declLineOf: (name: string) => number): BoundsFinding[] {
  const findings: BoundsFinding[] = [];
  const add = (kind: BoundsFinding['kind'], array: string, line: number, detail: string) =>
    findings.push({ group, file: rel, line, array, kind, detail });

  const inDeclSpan = (pos: number): boolean => {
    for (const decls of arrays.values()) {
      for (const d of decls) if (pos >= d.start && pos < d.end) return true;
    }
    return false;
  };
  const maxSize = (name: string): number | null => {
    const decls = arrays.get(name);
    if (!decls || decls.length === 0) return null;
    return Math.max(...decls.map((d) => d.size));
  };

  // Literal OOB: name[<digits>] with digits >= EVERY declared size of that
  // name in the file (conservative under #if-branch shadowing); declaration
  // positions themselves are excluded from the access scan.
  for (const m of body.matchAll(/\b([A-Za-z_]\w*)\s*\[\s*(\d+)\s*\]/g)) {
    const absPos = bodyStart + m.index;
    if (inDeclSpan(absPos)) continue;
    const size = maxSize(m[1]);
    if (size === null) continue;
    const idx = Number.parseInt(m[2], 10);
    if (idx >= size) {
      add('literal-oob', m[1], declLineOf(m[1]), `index ${idx} >= every declared size (max ${size}) of '${m[1]}'`);
    }
  }

  // Constant-trip loop OOB: for (int i = 0; i < K; ...) with body `arr[i]`.
  for (const lm of body.matchAll(/for\s*\(\s*int\s+([A-Za-z_]\w*)\s*=\s*0\s*;\s*\1\s*<\s*(\d+)\s*;/g)) {
    const v = lm[1], K = Number.parseInt(lm[2], 10);
    const headerEnd = lm.index + lm[0].length;
    const closeParen = body.indexOf(')', headerEnd);
    if (closeParen < 0) continue;
    let i = closeParen + 1;
    while (i < body.length && /\s/.test(body[i])) i++;
    let blockEnd = i;
    if (body[i] === '{') {
      let depth = 0;
      for (; i < body.length; i++) {
        if (body[i] === '{') depth++;
        else if (body[i] === '}') { depth--; if (depth === 0) { blockEnd = i + 1; break; } }
      }
    } else {
      blockEnd = body.indexOf(';', i) + 1 || i;
    }
    const loopBody = body.slice(closeParen + 1, blockEnd);
    // A `break` makes the effective trip dynamic (Barbatos bubble-sort
    // pattern: `if (j >= count - 1 - k) break;` bounds j+1 by count). The
    // constant-trip rule is only sound for break-free loops — never fabricate.
    if (/\bbreak\b/.test(loopBody)) continue;
    for (const m of loopBody.matchAll(new RegExp(`\\b([A-Za-z_]\\w*)\\s*\\[\\s*${v}\\s*(?:\\+\\s*(\\d+))?\\s*\\]`, 'g'))) {
      const absPos = bodyStart + lm.index + m.index;
      if (inDeclSpan(absPos)) continue;
      const size = maxSize(m[1]);
      if (size === null) continue;
      const offset = m[2] ? Number.parseInt(m[2], 10) : 0;
      if (K + offset > size) {
        add('loop-oob', m[1], declLineOf(m[1]), `constant-trip loop (${v} < ${K}) indexes '${m[1]}'[${v}${offset ? '+' + offset : ''}] up to index ${K + offset - 1} >= declared size ${size}`);
      }
    }
  }
  return findings;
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
  const findings: BoundsFinding[] = [];
  let functionsScanned = 0;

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
      const arrays = collectArrays(stripped, rel);
      if (arrays.size === 0) continue;
      for (const f of mod.functions) {
        functionsScanned++;
        const body = stripped.slice(f.bodyStart, f.bodyEnd);
        const declLineOf = (name: string) => arrays.get(name)?.line ?? f.line;
        findings.push(...auditBody(g.name, rel, f, body, f.bodyStart, arrays, declLineOf));
      }
    }
  }

  findings.sort((a, b) => a.file.localeCompare(b.file) || a.line - b.line || a.array.localeCompare(b.array));
  if (json) {
    console.log(JSON.stringify({ functionsScanned, findings }, null, 2));
  } else {
    console.log(`array bounds: ${functionsScanned} function(s) scanned, ${findings.length} finding(s)`);
    for (const f of findings) console.log(`  [${f.kind}] [${f.group}] ${f.file}:${f.line} ${f.array} — ${f.detail}`);
  }
  return findings.length === 0 ? 0 : 1;
}

// ------------------------------------------------------------------ selftest --
function selfTestSuite(): number {
  const assertions: [string, boolean][] = [];
  const run = (src: string): BoundsFinding[] => {
    const stripped = stripComments(src);
    const mod = parseModule(src, 't.fx');
    const arrays = collectArrays(stripped, 't.fx');
    const out: BoundsFinding[] = [];
    for (const f of mod.functions) {
      const body = stripped.slice(f.bodyStart, f.bodyEnd);
      out.push(...auditBody('G', 't.fx', f, body, f.bodyStart, arrays, (n) => arrays.get(n)?.[0]?.line ?? f.line));
    }
    return out;
  };

  // Clean: in-range literal + in-range loop.
  const c1 = run('static const float W[4] = {1,2,3,4};\nfloat f() { return W[3] + W[0]; }');
  assertions.push(['in-range literal is clean', c1.length === 0]);

  // Literal OOB.
  const f1 = run('static const float W[4] = {1,2,3,4};\nfloat f() { return W[4]; }');
  assertions.push(['literal at size flagged', f1.length === 1 && f1[0].kind === 'literal-oob']);
  const f2 = run('static const int K[2] = {0,1};\nfloat f() { return K[9]; }');
  assertions.push(['literal far past size flagged', f2.length === 1]);

  // Constant-trip loop OOB.
  const f3 = run('static const float3 T[8] = {0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0};\nfloat3 f() { float3 s = 0; [unroll] for (int i = 0; i < 9; i++) s += T[i]; return s; }');
  assertions.push(['loop trip 9 over size-8 array flagged', f3.length === 1 && f3[0].kind === 'loop-oob']);

  // Constant-trip loop in range.
  const c2 = run('static const float3 T[8] = {0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0};\nfloat3 f() { float3 s = 0; for (int i = 0; i < 8; i++) s += T[i]; return s; }');
  assertions.push(['loop trip 8 on size-8 array is clean', c2.length === 0]);

  // Loop with offset.
  const f4 = run('static const float P[4] = {0,0,0,0};\nfloat f() { float s = 0; for (int i = 0; i < 4; i++) s += P[i + 1]; return s; }');
  assertions.push(['loop with +offset past end flagged', f4.length === 1]);

  // Variable index: skipped (never fabricated).
  const c3 = run('static const float W[4] = {1,2,3,4};\nfloat f(int k) { return W[k]; }');
  assertions.push(['variable index skipped', c3.length === 0]);

  // Unknown size: skipped.
  const c4 = run('float f() { float w[4]; w[7] = 1; return w[7]; }');
  assertions.push(['local array without initializer still checked for literal OOB', c4.length >= 1]);

  return finalize(assertions);
}

function finalize(assertions: [string, boolean][]): number {
  let failed = 0;
  for (const [name, ok] of assertions) {
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}`);
    if (!ok) failed++;
  }
  console.log(`array-bounds self-test: ${assertions.length - failed}/${assertions.length} passed`);
  return failed === 0 ? 0 : 1;
}

if (import.meta.main) {
  process.exit(main());
}
