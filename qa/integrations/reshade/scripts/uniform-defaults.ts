/**
 * uniform-defaults.ts — uniform default-value sanity gate (round 8; tier 2,
 * mandate requirement 1/5/7).
 *
 * Round 6 fixed dozens of widget defects (ui_type mismatches, dead ui_items,
 * missing ui_min/ui_max) by hand. One defect class was out of that round's
 * scope: the DEFAULT VALUE itself contradicting the widget metadata it sits
 * next to. An out-of-range default is a real user-facing bug — the overlay
 * clamps or rejects it, or the combo starts pointing past its item list.
 *
 * Checks (all deterministic, on the raw parse — the same authoritative parse
 * every other audit uses):
 *   numeric-out-of-range  — scalar float/int uniform whose default lies
 *                           outside [ui_min, ui_max] (1e-6 relative tolerance)
 *   inverted-range        — ui_min >= ui_max on a scalar numeric uniform
 *   combo-default-oob     — combo/radio/list uniform whose default index is
 *                           outside [0, ui_item_count) (int-typed uniforms;
 *                           a combo over float uniforms is flagged because
 *                           the overlay indexes items by integer)
 *   combo-items-missing   — ui_type="combo" without parseable ui_items
 *
 * Skipped (never fabricated): uniforms without ui annotations, non-scalar
 * types (float2/3/4, matrix) whose defaults are constructors, brace-initial
 * uniforms (not recorded as uniforms by the parser — round-7 quirk),
 * uniforms with a `source` annotation (runtime-provided, widget hidden).
 *
 * Cross-tool scope note: `radio`/`list` without ui_items is the doc-block /
 * help-text convention classified by audit-ui-annotations since round 6
 * (LIMITATIONS.md: "bool radios and ui_text doc blocks are classified
 * instead of flagged"); re-flagging it here would duplicate that tool's
 * adjudicated residue. `combo-items-missing` therefore applies to
 * ui_type="combo" only.
 *
 * Documented declines: findings that are real metadata contradictions but
 * deliberately NOT changed (with written proof in DECLINES below — changing
 * them would alter visual output or fight an upstream contract). They are
 * reported with declined=true and do not fail the gate; anything NOT in the
 * list fails it.
 *
 * Usage:
 *   bun scripts/uniform-defaults.ts                gate the whole tree
 *   bun scripts/uniform-defaults.ts --group NAME   one group
 *   bun scripts/uniform-defaults.ts --json         machine-readable output
 *   bun scripts/uniform-defaults.ts --self-test    deterministic assertion suite
 *
 * Exit codes: 0 = no findings, 1 = findings or self-test failure, 2 = usage.
 * Read-only.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { loadConfigs } from '../tools/harness/src/config.ts';
import { discoverGroups } from '../tools/harness/src/sandbox.ts';
import { parseModule } from '../tools/harness/src/fxlang.ts';
import type { FxUniform } from '../tools/harness/src/types.ts';

export interface UniformFinding {
  group: string;
  file: string;
  line: number;
  uniform: string;
  kind: 'numeric-out-of-range' | 'inverted-range' | 'combo-default-oob' | 'combo-items-missing';
  detail: string;
}

const SCALAR_TYPES = new Set(['float', 'int', 'float1', 'int1', 'double', 'half']);

/**
 * Written-proof declines, keyed "<group-relative-path>:<uniform>". Each entry
 * was triaged against the real shader code; the proof is the reason string.
 * Removing an entry after fixing the underlying metadata is the intended
 * lifecycle; the gate fails on any NEW location.
 */
export const DECLINES: Record<string, string> = {
  'ZenteonFX/Zenteon_PaletteMap.fx:HUE_QUANT':
    'Hidden internal uniform (hidden=true): default 255 makes round(z*255)/255 an effective no-op, i.e. quantization intentionally OFF out of the box; the ui_min/ui_max 1..8 metadata is inert because the widget never renders. Changing the default to the declared range would ALTER the effect\'s default visual output (mandate: preserve behavior).',
};

export function declineKey(f: { file: string; uniform: string }): string {
  return `${f.file}:${f.uniform}`;
}

function isDeclined(f: { file: string; uniform: string }): boolean {
  // DECLINES keys use the full shaders-root-relative path (group prefix
  // included), which is exactly what fxlang records in FxUniform.file.
  return `${f.file}:${f.uniform}` in DECLINES;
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
      console.error('usage: uniform-defaults.ts [--group NAME] [--json] [--self-test]');
      process.exit(2);
    }
  }
  return { onlyGroup, json, selfTest };
}

export function parseNumber(s: string | undefined): number | null {
  if (s === undefined) return null;
  const t = s.trim();
  if (!/^[-+]?(\d+\.?\d*|\.\d+)([eE][-+]?\d+)?$/.test(t)) return null;
  const v = Number(t);
  return Number.isFinite(v) ? v : null;
}

/** Audit one parsed uniform; returns 0..n findings. Exported for self-test. */
export function auditUniform(group: string, u: FxUniform): UniformFinding[] {
  const out: UniformFinding[] = [];
  const a = u.annotations;
  const uiType = (a['ui_type'] ?? '').trim();
  if (!uiType || u.hasSource) return out;
  const base = { group, file: u.file, line: u.line, uniform: u.name };

  if (uiType === 'combo') {
    const items = a['ui_items'];
    if (items === undefined || items.trim() === '') {
      out.push({ ...base, kind: 'combo-items-missing', detail: `ui_type=combo without a ui_items annotation` });
      return out;
    }
    // ReShade overlay convention: ui_items entries are separated by NUL
    // escapes ("A\0B\0") in the wild (ZenteonFX et al.); some packages use
    // "\n" or literal newlines. All three split forms are accepted.
    const itemCount = items.split(/\\0|\\n|\r?\n/).filter((l) => l.trim() !== '').length;
    if (itemCount === 0) {
      out.push({ ...base, kind: 'combo-items-missing', detail: 'ui_items present but contains no items' });
      return out;
    }
    // The overlay indexes items with an integer: int/uint uniforms are the
    // supported scalar types (round-6 audit precedent: bool combos are inert
    // — classified, not flagged — so bool is NOT flagged here either; float
    // combos are flagged because item indexing is meaningless on floats).
    const t = u.type;
    const isIntLike = t === 'int' || t === 'int1' || t === 'uint' || t === 'uint1';
    const isBool = t === 'bool' || t === 'bool1';
    if (!isIntLike && !isBool) {
      out.push({ ...base, kind: 'combo-default-oob', detail: `ui_type=combo on ${t} uniform (item indexing needs an integer uniform)` });
      return out;
    }
    if (!isIntLike) return out; // bool combo: inert per official reference (round-6 classification)
    const d = parseNumber(u.defaultValue ?? undefined);
    if (d !== null && (d < 0 || d >= itemCount)) {
      out.push({ ...base, kind: 'combo-default-oob', detail: `default ${d} outside item index range [0, ${itemCount})` });
    }
    return out;
  }

  if (!SCALAR_TYPES.has(u.type)) return out; // float2/3/4, matrices: constructor defaults, skip
  const min = parseNumber(a['ui_min']);
  const max = parseNumber(a['ui_max']);
  if (min !== null && max !== null && min >= max) {
    out.push({ ...base, kind: 'inverted-range', detail: `ui_min (${min}) >= ui_max (${max})` });
    return out; // range itself broken: out-of-range comparison would be noise
  }
  const d = parseNumber(u.defaultValue ?? undefined);
  if (d === null) return out; // no default or non-numeric default expression: nothing to prove
  if ((min !== null && d < min - 1e-6) || (max !== null && d > max + 1e-6)) {
    out.push({ ...base, kind: 'numeric-out-of-range', detail: `default ${d} outside [ui_min ${min ?? '−∞'}, ui_max ${max ?? '+∞'}]` });
  }
  return out;
}

/** All .fx/.fxh/.h definition files under a group directory (sorted, stable).
 *  shallow=true lists only files directly inside the directory. */
function groupDefFiles(groupDir: string, opts: { shallow?: boolean } = {}): string[] {
  const out: string[] = [];
  const walk = (root: string, depth: number): void => {
    let entries: fs.Dirent[];
    try {
      entries = fs.readdirSync(root, { withFileTypes: true });
    } catch {
      return;
    }
    for (const e of entries) {
      const p = path.join(root, e.name);
      if (e.isDirectory()) {
        if (!opts.shallow) walk(p, depth + 1);
      } else if (e.isFile() && /\.(fx|fxh|h)$/.test(e.name)) out.push(p);
    }
  };
  walk(groupDir, 0);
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
  const findings: UniformFinding[] = [];
  let uniformsAudited = 0;

  for (const g of groups) {
    if (onlyGroup && g.name !== onlyGroup) continue;
    // The _root pseudo-group owns ONLY the files directly under the shaders
    // root (ReShade.fxh, Blending.fxh, ...); its walk would otherwise cover
    // the whole tree and double-audit every real group's files.
    const files = g.name === '_root' ? groupDefFiles(g.dir, { shallow: true }) : groupDefFiles(g.dir);
    for (const abs of files) {
      const rel = path.relative(cfg.shadersRoot, abs).split(path.sep).join('/');
      let text: string;
      try {
        text = fs.readFileSync(abs, 'utf8');
      } catch {
        continue;
      }
      let mod;
      try {
        mod = parseModule(text, rel);
      } catch {
        continue; // parser derailment files are the documented blind spot of every raw-parse audit
      }
      for (const u of mod.uniforms) {
        uniformsAudited++;
        findings.push(...auditUniform(g.name, u));
      }
    }
  }

  findings.sort((a, b) => a.group.localeCompare(b.group) || a.file.localeCompare(b.file) || a.line - b.line || a.uniform.localeCompare(b.uniform));
  if (json) {
    console.log(JSON.stringify({
      uniformsAudited,
      findings: findings.map((f) => ({ ...f, declined: isDeclined(f) })),
    }, null, 2));
  } else {
    const live = findings.filter((f) => !isDeclined(f));
    const declined = findings.filter((f) => isDeclined(f));
    console.log(`uniform defaults: ${uniformsAudited} uniform(s) audited, ${live.length} finding(s), ${declined.length} documented decline(s)`);
    for (const f of live) console.log(`  [${f.kind}] [${f.group}] ${f.file}:${f.line} ${f.uniform} — ${f.detail}`);
    for (const f of declined) console.log(`  [${f.kind}] [${f.group}] ${f.file}:${f.line} ${f.uniform} — DECLINED: ${DECLINES[declineKey(f)].slice(0, 100)}...`);
  }
  const failing = findings.filter((f) => !isDeclined(f));
  return failing.length === 0 ? 0 : 1;
}

// ------------------------------------------------------------------ selftest --
function selfTestSuite(): number {
  const assertions: [string, boolean][] = [];
  const parse = (src: string): FxUniform[] => parseModule(src, 't.fx').uniforms;
  const auditAll = (src: string): UniformFinding[] => parse(src).flatMap((u) => auditUniform('G', u));

  // In-range slider default: clean.
  const f1 = auditAll('uniform float X < ui_type="slider"; ui_min=0.0; ui_max=1.0; > = 0.5;');
  assertions.push(['in-range slider default is clean', f1.length === 0]);

  // Out-of-range (above max).
  const f2 = auditAll('uniform float X < ui_type="slider"; ui_min=0.0; ui_max=1.0; > = 1.5;');
  assertions.push(['default above ui_max flagged', f2.length === 1 && f2[0].kind === 'numeric-out-of-range']);

  // Out-of-range (below min).
  const f3 = auditAll('uniform float X < ui_type="drag"; ui_min=2.0; ui_max=5.0; > = 1.0;');
  assertions.push(['default below ui_min flagged', f3.length === 1 && f3[0].kind === 'numeric-out-of-range']);

  // Inverted range.
  const f4 = auditAll('uniform float X < ui_type="slider"; ui_min=5.0; ui_max=2.0; > = 3.0;');
  assertions.push(['inverted ui_min/ui_max flagged', f4.length === 1 && f4[0].kind === 'inverted-range']);

  // Combo with valid default (both separator conventions).
  const f5 = auditAll('uniform int Mode < ui_type="combo"; ui_items="Low\\0Medium\\0High"; > = 1;');
  assertions.push(['combo (NUL-separated) default inside items is clean', f5.length === 0]);
  const f5b = auditAll('uniform int Mode < ui_type="combo"; ui_items="Low\\nMedium\\nHigh"; > = 2;');
  assertions.push(['combo (\\n-separated) default inside items is clean', f5b.length === 0]);

  // Combo default past the item list (int-typed).
  const f6 = auditAll('uniform int Mode < ui_type="combo"; ui_items="Low\\0Medium\\0High"; > = 3;');
  assertions.push(['combo default past item list flagged', f6.length === 1 && f6[0].kind === 'combo-default-oob']);

  // Negative combo default.
  const f7 = auditAll('uniform int Mode < ui_type="combo"; ui_items="Low\\0Medium"; > = -1;');
  assertions.push(['negative combo default flagged', f7.length === 1 && f7[0].kind === 'combo-default-oob']);

  // Combo on float uniform: flagged (integer indexing).
  const f8 = auditAll('uniform float Mode < ui_type="combo"; ui_items="A\\0B"; > = 0.0;');
  assertions.push(['combo on float uniform flagged', f8.length === 1 && f8[0].kind === 'combo-default-oob']);

  // Combo without ui_items.
  const f9 = auditAll('uniform int Mode < ui_type="combo"; > = 0;');
  assertions.push(['combo without ui_items flagged', f9.length === 1 && f9[0].kind === 'combo-items-missing']);

  // Skips: no ui annotations, sourced uniform, vector type, no default.
  const s1 = auditAll('uniform float X < ui_label="x"; > = 9.0;');
  const s2 = auditAll('uniform float TIMER < source="timer"; ui_type="slider"; ui_min=0; ui_max=1; > = 9.0;');
  const s3 = auditAll('uniform float3 V < ui_type="color"; > = float3(1, 0, 0);');
  const s4 = auditAll('uniform float X < ui_type="slider"; ui_min=0.0; ui_max=1.0; >;');
  assertions.push(['uniform without ui_type skipped', s1.length === 0]);
  assertions.push(['sourced uniform skipped', s2.length === 0]);
  assertions.push(['vector (color) uniform skipped', s3.length === 0]);
  assertions.push(['defaultless uniform skipped', s4.length === 0]);

  // Int scalar with range.
  const f10 = auditAll('uniform int N < ui_type="drag"; ui_min=1; ui_max=8; > = 9;');
  assertions.push(['int default above ui_max flagged', f10.length === 1 && f10[0].kind === 'numeric-out-of-range']);

  // Boundary equality is in-range (tolerance).
  const f11 = auditAll('uniform float X < ui_type="slider"; ui_min=0.0; ui_max=1.0; > = 1.0;');
  assertions.push(['default exactly at ui_max is in range', f11.length === 0]);

  // Decline mechanism: a finding at a declined key is recognized (same logic
  // as main()'s isDeclined — verified here against the real DECLINES table).
  const declineProbe = auditAll('uniform float HUE_QUANT < ui_type="slider"; ui_min=1; ui_max=8; hidden=true; > = 255;');
  assertions.push(['HUE_QUANT pattern yields exactly one finding', declineProbe.length === 1]);
  assertions.push(['HUE_QUANT key resolves to a documented decline', isDeclined({ file: 'ZenteonFX/Zenteon_PaletteMap.fx', uniform: 'HUE_QUANT' })]);
  assertions.push(['non-declined file is not declined', !isDeclined({ file: 'ZenteonFX/Other.fx', uniform: 'HUE_QUANT' })]);

  // uint combos are accepted (overlay supports integer indexing on uint).
  const f12 = auditAll('uniform uint Mode < ui_type="combo"; ui_items="A\\0B\\0C"; > = 2;');
  assertions.push(['uint combo with in-range default is clean', f12.length === 0]);
  // bool combos are inert per the official reference (round-6 classification).
  const f13 = auditAll('uniform bool Mode < ui_type="combo"; ui_items="A\\0B"; > = 0;');
  assertions.push(['bool combo is inert (not flagged)', f13.length === 0]);

  return finalize(assertions);
}

function finalize(assertions: [string, boolean][]): number {
  let failed = 0;
  for (const [name, ok] of assertions) {
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}`);
    if (!ok) failed++;
  }
  console.log(`uniform-defaults self-test: ${assertions.length - failed}/${assertions.length} passed`);
  return failed === 0 ? 0 : 1;
}

if (import.meta.main) {
  process.exit(main());
}
