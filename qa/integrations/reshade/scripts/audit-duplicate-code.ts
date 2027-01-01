/**
 * audit-duplicate-code.ts — tree-wide duplicate-logic + resource-reuse audit
 * (requirements 2, 3, 10 support; hardening round 4).
 *
 * Reuses the harness's own FX parser and dependency resolution (fxlang.ts,
 * config.ts, sandbox.ts) so function/texture/sampler models are exactly as
 * authoritative as the harness gates — no re-implementation, no
 * comment-induced false positives (stripComments preserves offsets, so
 * bodyStart/bodyEnd stay valid against the stripped text).
 *
 * Audits:
 *   A. dup-function          : exact duplicate function definitions within one
 *                               group (normalized name+returnType+params+body
 *                               key), at least one copy NOT preprocessor-guarded
 *                               and NOT referencing file-local state. Primary
 *                               consolidation candidates for a group-shared
 *                               header (requirement 3). Name-keyed: differently
 *                               named same-body functions are legal overloads,
 *                               not duplicates (round-4 refinement).
 *   B. dup-function-stateful : duplicates whose signature/body reference
 *                               file-local uniforms, textures, samplers, or
 *                               struct types. Consolidatable only when the
 *                               state moves with the function; triage required.
 *   C. dup-function-cond     : duplicate bodies inside #if/#ifdef regions —
 *                               preprocessor alternatives, not simultaneously
 *                               live duplicates (documented decline class,
 *                               reported for transparency).
 *   D. dup-sampler           : one file declares >=2 samplers bound to the SAME
 *                               texture with IDENTICAL state sets — one sampler
 *                               suffices (fewer runtime state objects).
 *   E. texture-consolidation-candidate (info): one file, >=2 effect-owned
 *                               (non-semantic, non-source, non-pooled) textures
 *                               with identical dimensions + format + mip levels.
 *                               Requires simultaneous-use analysis before any
 *                               merge (ping-pong buffers are intentionally
 *                               separate) — reported as info, never auto-fixed.
 *   F. texture-dead        : an effect-owned texture never bound by any sampler,
 *                               never a pass render target, and never mentioned
 *                               anywhere else in the file beyond its own
 *                               declaration (comments stripped; macro-valued
 *                               references conservatively keep it alive via
 *                               the whole-text word scan). Dead allocation —
 *                               wastes VRAM and inflates the perf footprint
 *                               model (requirements 2, 10).
 *
 * Vertex-shader boilerplate: functions named PostProcessVS / MainVS (the
 * canonical ReShade fullscreen-triangle vertex shader) are reported like any
 * duplicate, with an explicit boilerplate note — consolidation into a group
 * header is possible but idiomatic per file; triagers decide per group.
 *
 * Known conservative blind spot (documented for triagers):
 *   - macros can make two visually different bodies semantically identical or
 *     vice versa (macro expansion is not simulated); all classes are triaged
 *     manually before any action.
 *   - state detection is name-based on the declaring file; a parameter that
 *     shadows a state name may misclassify a pure function as stateful
 *     (conservative direction: no bad consolidations, only missed ones).
 *
 * Usage:
 *   bun scripts/audit-duplicate-code.ts                 tree audit (all groups)
 *   bun scripts/audit-duplicate-code.ts --except NAME   exclude a group (repeatable)
 *   bun scripts/audit-duplicate-code.ts --group NAME    restrict to one group
 *   bun scripts/audit-duplicate-code.ts --self-test     deterministic assertion suite
 *
 * Determinism: all output lists are sorted; no timestamps, no wall-clock.
 * Exit codes: 0 = run completed, 1 = internal error or self-test failure,
 *             2 = usage error.
 * Read-only: writes nothing except stdout.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { loadConfigs } from '../tools/harness/src/config.ts';
import { discoverGroups } from '../tools/harness/src/sandbox.ts';
import { buildDependencyGraph } from '../tools/harness/src/deps.ts';
import { readFileText } from '../tools/harness/src/util.ts';
import { stripComments, parseFile, lineStartsOf } from '../tools/harness/src/fxlang.ts';
import type { FxModule as ParsedModule, FxFunction } from '../tools/harness/src/types.ts';

// ---------------------------------------------------------------- arguments --
// Parsed inside main(), never at module top level: importing this module
// (e.g. from a sandbox residue checker) must not see the importer's argv.
function parseArgs(): { exceptGroups: Set<string>; onlyGroup: string | null } {
  const exceptGroups = new Set<string>();
  let onlyGroup: string | null = null;
  for (let i = 0; i < process.argv.slice(2).length; i++) {
    const a = process.argv[2 + i];
    if (a === '--except') exceptGroups.add(process.argv[3 + i++]);
    else if (a === '--group') onlyGroup = process.argv[3 + i++];
    else if (a === '--self-test') { /* handled by driver */ }
    else {
      console.error(`error: unknown argument '${a}'`);
      console.error('usage: audit-duplicate-code.ts [--except NAME]... [--group NAME] [--self-test]');
      process.exit(2);
    }
  }
  return { exceptGroups, onlyGroup };
}

// ------------------------------------------------------------------ helpers --
/** Canonical per-file vertex-shader entry points (ReShade fullscreen triangle). */
const VERTEX_BOILERPLATE = new Set(['PostProcessVS', 'MainVS']);

/** Normalize a function's name+signature+body for duplicate comparison:
 *  collapse all whitespace runs to single spaces and trim. Comment-free input
 *  expected (parseFile already stripped comments with offsets preserved).
 *  Round-4 refinement: the function NAME is part of the key — differently
 *  named same-signature/same-body functions are legal distinct overloads
 *  (e.g. maxc/minc scalar cases, off5/ioff static-const initializers,
 *  GetResolution vs ReShade::GetScreenSize) and consolidating them would
 *  require call-site rewrites, so they are not duplicates. */
export function normalizeFunction(fn: { name?: string; returnType: string; params: string; body: string }): string {
  return `${fn.name ?? ''}|${fn.returnType}|${fn.params}|${fn.body}`.replace(/\s+/g, ' ').trim();
}

/** Extract the source text of a function body from stripped text. */
export function functionBody(strippedText: string, fn: FxFunction): string {
  return strippedText.slice(fn.bodyStart, fn.bodyEnd + 1);
}

/**
 * Offset spans of preprocessor-conditional regions (#if/#ifdef/#ifndef ..
 * #endif, including #else/#elif branches) in comment-stripped text.
 * Conservative: the WHOLE span from the opening directive to its #endif is
 * returned, so a function in either branch is reported as guarded.
 */
export function conditionalRegions(strippedText: string): { start: number; end: number }[] {
  const regions: { start: number; end: number }[] = [];
  const stack: { start: number }[] = [];
  let offset = 0;
  for (const line of strippedText.split('\n')) {
    const trimmed = line.trim();
    if (/^#\s*(if|ifdef|ifndef)\b/.test(trimmed)) {
      stack.push({ start: offset });
    } else if (/^#\s*endif\b/.test(trimmed)) {
      const open = stack.pop();
      if (open) regions.push({ start: open.start, end: offset + line.length });
    }
    offset += line.length + 1; // +1 for '\n' (last line may lack it; harmless)
  }
  return regions;
}

function inRegions(offset: number, regions: { start: number; end: number }[]): boolean {
  return regions.some((r) => offset >= r.start && offset <= r.end);
}

/** File-local struct type names declared at top level (comments stripped). */
function structNames(strippedText: string): Set<string> {
  const names = new Set<string>();
  for (const m of strippedText.matchAll(/\bstruct\s+([A-Za-z_]\w*)\s*\{/g)) names.add(m[1]);
  return names;
}

const escapeRe = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

function countWordRefs(text: string, name: string): number {
  return (text.match(new RegExp(`\\b${escapeRe(name)}\\b`, 'g')) ?? []).length;
}

/** Classification of one duplicate set member. */
export type DupClass = 'pure' | 'stateful' | 'conditional';

/** Decide why a function instance is not a plain consolidation candidate. */
export function classifyFunction(
  fn: FxFunction,
  body: string,
  ownText: string,
  mod: ParsedModule,
  regions: { start: number; end: number }[],
): { cls: DupClass; reason: string } {
  if (inRegions(fn.bodyStart, regions)) {
    return { cls: 'conditional', reason: 'inside #if/#ifdef region (preprocessor alternative)' };
  }
  const sigAndBody = `${fn.returnType} ${fn.params} ${body}`;
  const stateNames = new Set<string>();
  for (const u of mod.uniforms) stateNames.add(u.name);
  for (const t of mod.textures) stateNames.add(t.name);
  for (const s of mod.samplers) stateNames.add(s.name);
  const structs = structNames(ownText);
  for (const st of structs) {
    if (sigAndBody.includes(st)) {
      return { cls: 'stateful', reason: `references file-local struct '${st}'` };
    }
  }
  for (const name of stateNames) {
    if (name === fn.name) continue; // recursion is not a state reference
    if (countWordRefs(sigAndBody, name) > 0) {
      return { cls: 'stateful', reason: `references file-local state '${name}'` };
    }
  }
  return { cls: 'pure', reason: 'pure (no file-local state references)' };
}

export type FindingKind =
  | 'dup-function'
  | 'dup-function-stateful'
  | 'dup-function-cond'
  | 'dup-sampler'
  | 'texture-consolidation-candidate'
  | 'texture-dead';

export interface DupFinding {
  group: string;
  file: string; // codebase-relative
  line: number;
  name: string;
  kind: FindingKind;
  copies: number; // total identical copies in the group
  detail: string;
}

const SAMPLER_STATE_ORDER = (a: Record<string, string>, b: Record<string, string>): boolean => {
  const ka = Object.keys(a).sort();
  const kb = Object.keys(b).sort();
  if (ka.length !== kb.length) return false;
  for (let i = 0; i < ka.length; i++) {
    if (ka[i] !== kb[i]) return false;
    if (a[ka[i]] !== b[kb[i]]) return false;
  }
  return true;
};

/** Audit one group's parsed modules for all duplicate classes. */
export function auditGroupDuplicates(
  group: string,
  files: string[],                       // absolute module files of the group
  parsed: Map<string, ParsedModule>,     // abs file -> parsed module
  strippedOf: (f: string) => string,
  relOf: (f: string) => string,          // abs -> codebase-relative
): DupFinding[] & { guardedSamplerSkips?: number } {
  const findings: DupFinding[] & { guardedSamplerSkips?: number } = [];

  // --- A/B/C: duplicate functions (group-scoped, exact normalized bodies) ---
  const sets = new Map<string, { fn: FxFunction; file: string; body: string; cls: DupClass; reason: string }[]>();
  for (const f of files) {
    const mod = parsed.get(f);
    if (!mod) continue;
    const ownText = strippedOf(f);
    const regions = conditionalRegions(ownText);
    for (const fn of mod.functions) {
      const body = functionBody(ownText, fn);
      const norm = normalizeFunction({ name: fn.name, returnType: fn.returnType, params: fn.params, body });
      const { cls, reason } = classifyFunction(fn, body, ownText, mod, regions);
      const list = sets.get(norm) ?? [];
      list.push({ fn, file: f, body, cls, reason });
      sets.set(norm, list);
    }
  }
  for (const [, list] of sets) {
    if (list.length < 2) continue;
    const copies = list.length;
    const boilerplate = VERTEX_BOILERPLATE.has(list[0].fn.name)
      ? 'vertex-shader boilerplate (canonical fullscreen triangle; idiomatic per file)'
      : null;
    // Emit one finding per copy EXCEPT the first (canonical) instance.
    for (let i = 1; i < list.length; i++) {
      const inst = list[i];
      const first = list[0];
      const firstLoc = `${relOf(first.file)}:${first.fn.line}`;
      if (inst.cls === 'conditional' && first.cls === 'conditional') {
        findings.push({
          group, file: relOf(inst.file), line: inst.fn.line, name: inst.fn.name,
          kind: 'dup-function-cond', copies,
          detail: `identical to ${firstLoc}; both ${inst.reason}${boilerplate ? `; ${boilerplate}` : ''}`,
        });
      } else if (inst.cls === 'stateful' || first.cls === 'stateful') {
        const why = inst.cls === 'stateful' ? inst.reason : first.reason;
        findings.push({
          group, file: relOf(inst.file), line: inst.fn.line, name: inst.fn.name,
          kind: 'dup-function-stateful', copies,
          detail: `identical to ${firstLoc}; ${why}${boilerplate ? `; ${boilerplate}` : ''}`,
        });
      } else {
        findings.push({
          group, file: relOf(inst.file), line: inst.fn.line, name: inst.fn.name,
          kind: 'dup-function', copies,
          detail: `identical to ${firstLoc}; ${inst.reason}${boilerplate ? `; ${boilerplate}` : ''}`,
        });
      }
    }
  }

  // --- D: redundant same-file samplers ------------------------------------
  // Samplers whose declaration sits inside a #if/#ifdef region are skipped:
  // they are preprocessor alternatives (different runtime configurations,
  // different namespaces — e.g. Barbatos bb_mv.fxh's per-provider sFlow),
  // never simultaneously live, so "one sampler suffices" does not apply.
  let dupSamplerGuardSkipped = 0;
  for (const f of files) {
    const mod = parsed.get(f);
    if (!mod) continue;
    const ownText = strippedOf(f);
    const regions = conditionalRegions(ownText);
    const starts = lineStartsOf(ownText);
    const guarded = (line: number): boolean => {
      const off = line - 1 < starts.length ? starts[line - 1] : ownText.length;
      return inRegions(off, regions);
    };
    const byTexture = new Map<string, { name: string; states: Record<string, string>; line: number }[]>();
    for (const s of mod.samplers) {
      if (!s.texture) continue;
      if (guarded(s.line)) { dupSamplerGuardSkipped++; continue; }
      const list = byTexture.get(s.texture) ?? [];
      list.push({ name: s.name, states: s.states, line: s.line });
      byTexture.set(s.texture, list);
    }
    for (const [tex, list] of byTexture) {
      // group identical-state samplers within this texture's sampler set
      const stateSets: { states: Record<string, string>; members: { name: string; line: number }[] }[] = [];
      for (const s of list) {
        const hit = stateSets.find((x) => SAMPLER_STATE_ORDER(x.states, s.states));
        if (hit) hit.members.push({ name: s.name, line: s.line });
        else stateSets.push({ states: s.states, members: [{ name: s.name, line: s.line }] });
      }
      for (const setDef of stateSets) {
        if (setDef.members.length < 2) continue;
        for (let i = 1; i < setDef.members.length; i++) {
          const m = setDef.members[i];
          findings.push({
            group, file: relOf(f), line: m.line, name: m.name, kind: 'dup-sampler', copies: setDef.members.length,
            detail: `same texture '${tex}' + identical sampler states as '${setDef.members[0].name}' (line ${setDef.members[0].line}) — one sampler suffices`,
          });
        }
      }
    }
  }

  // --- E: texture consolidation candidates (same file, identical shape) -----
  for (const f of files) {
    const mod = parsed.get(f);
    if (!mod) continue;
    const owned = mod.textures.filter((t) => t.semantic === null && t.source === null && !t.pooled);
    for (let i = 1; i < owned.length; i++) {
      for (let j = 0; j < i; j++) {
        const a = owned[j], b = owned[i];
        const sameShape =
          a.dims === b.dims &&
          a.format === b.format &&
          a.mipLevels === b.mipLevels &&
          (a.widthExpression ?? null) === (b.widthExpression ?? null) &&
          (a.heightExpression ?? null) === (b.heightExpression ?? null) &&
          a.width === b.width && a.height === b.height && a.depth === b.depth;
        if (!sameShape) continue;
        findings.push({
          group, file: relOf(f), line: b.line, name: b.name, kind: 'texture-consolidation-candidate', copies: 2,
          detail: `same ${a.dims} shape/format/mips as '${a.name}' (line ${a.line}) — info only: verify techniques never need distinct persistent state before merging`,
        });
        break; // one finding per texture is enough for triage
      }
    }
  }

  // --- F: dead effect-owned textures (requirement 2/10: wasted VRAM) --------
  for (const f of files) {
    const mod = parsed.get(f);
    if (!mod) continue;
    const ownText = strippedOf(f);
    const bound = new Set<string>();
    for (const s of mod.samplers) if (s.texture) bound.add(s.texture);
    for (const tech of mod.techniques) for (const p of tech.passes) for (const rt of p.renderTargets) bound.add(rt);
    for (const t of mod.textures) {
      if (t.semantic !== null) continue; // runtime-bound by definition
      if (bound.has(t.name)) continue;
      // Whole-text conservative scan: the declaration itself contributes 1
      // mention; ANY other mention (macro-built sampler state, string, ui
      // annotation text) keeps the texture alive.
      const mentions = countWordRefs(ownText, t.name);
      if (mentions > 1) continue;
      findings.push({
        group, file: relOf(f), line: t.line, name: t.name, kind: 'texture-dead', copies: 1,
        detail: `${t.dims} ${t.format ?? 'default-format'} texture never sampled, never a render target, never mentioned outside its declaration${t.source ? ` (source '${t.source}' also unreferenced)` : ''} — dead allocation; verify with compile+goldens before removal`,
      });
    }
  }

  findings.guardedSamplerSkips = dupSamplerGuardSkipped;
  return findings;
}

// ---------------------------------------------------------------- self test --
function runSelfTest(): { pass: boolean; total: number; failed: string[] } {
  const failed: string[] = [];
  let total = 0;
  const check = (cond: boolean, label: string) => {
    total++;
    if (!cond) failed.push(label);
  };

  // Harness helpers: build parsed modules from synthetic sources.
  const audit = (sources: Record<string, string>): DupFinding[] => {
    const parsed = new Map<string, ParsedModule>();
    const strippedOf = (f: string) => stripComments(sources[f] ?? '');
    const parsedMap = new Map<string, ParsedModule>();
    for (const [f, src] of Object.entries(sources)) {
      parsedMap.set(f, parseFile(stripComments(src), f));
    }
    parsed.clear();
    for (const [f, m] of parsedMap) parsed.set(f, m);
    return auditGroupDuplicates(
      'T',
      [...parsed.keys()],
      parsed,
      strippedOf,
      (f) => f,
    );
  };
  const kindsOf = (fs: DupFinding[], name: string) => fs.filter((f) => f.name === name).map((f) => f.kind);

  // --- A: pure cross-file duplicate (one finding per extra copy)
  const fa = audit({
    'a.fx': 'float3 Tone(float3 c) { return c * 2.0; } float4 PS() : COLOR { return Tone(1); }',
    'b.fx': 'float3   Tone(float3 c)\n{ /* drifted comment only */ return c * 2.0; } float4 PS() : COLOR { return Tone(1); }',
  });
  check(fa.filter((f) => f.kind === 'dup-function' && f.name === 'Tone').length === 1, `A: whitespace/comment-drifted duplicates found (got ${fa.filter((f) => f.kind === 'dup-function').length})`);
  check(fa[0]?.copies === 2, 'A: copies = 2');
  check(fa[0]?.detail.includes('identical to a.fx:1'), 'A: detail names canonical location');

  // --- A: distinct bodies with same name are NOT duplicates
  const fb = audit({
    'a.fx': 'float W(float x) { return x + 1.0; }',
    'b.fx': 'float W(float x) { return x + 2.0; }',
  });
  check(fb.filter((f) => f.kind === 'dup-function').length === 0, 'A: different bodies not duplicates');

  // --- A: signature differences are NOT duplicates (overloads)
  const fc = audit({
    'a.fx': 'float S(float x) { return x; }',
    'b.fx': 'float S(float2 x) { return x.x; }',
  });
  check(fc.filter((f) => f.kind === 'dup-function').length === 0, 'A: overloads not duplicates');

  // --- A: differently-NAMED same-signature same-body functions are NOT duplicates
  // (round-4 refinement: name is part of the dup key — legal overloads, not copies)
  const fc2 = audit({
    'a.fx': 'float maxc(float x) { return x; }',
    'b.fx': 'float minc(float x) { return x; }',
  });
  check(fc2.filter((f) => f.kind === 'dup-function').length === 0, 'A: different-name same-body functions not duplicates');

  // --- A: same-name functions in "different groups" never meet (group-scoped)
  check(audit({ 'a.fx': 'float G() { return 1.0; }' }).length === 0, 'A: single copy produces no finding');

  // --- B: stateful duplicate (references file-local uniform)
  const fd = audit({
    'a.fx': 'uniform float Strength; float Apply(float c) { return c * Strength; }',
    'b.fx': 'uniform float Strength; float Apply(float c) { return c * Strength; }',
  });
  check(kindsOf(fd, 'Apply').includes('dup-function-stateful'), 'B: uniform-referencing duplicate classified stateful');

  // --- B: struct-referencing duplicate
  const fe = audit({
    'a.fx': 'struct V { float2 uv; }; float4 SampleV(V v) { return float4(v.uv, 0, 1); }',
    'b.fx': 'struct V { float2 uv; }; float4 SampleV(V v) { return float4(v.uv, 0, 1); }',
  });
  check(kindsOf(fe, 'SampleV').includes('dup-function-stateful'), 'B: struct-referencing duplicate classified stateful');

  // --- C: conditional duplicates (preprocessor alternatives)
  const ff = audit({
    'a.fx': '#if 1\nfloat Alt(float x) { return x; }\nfloat Alt(float x) { return x; }\n#endif',
  });
  check(kindsOf(ff, 'Alt').includes('dup-function-cond'), 'C: #if-guarded duplicates classified conditional');

  // --- C: mixed conditional + unguarded copy promotes the set out of C
  const fg = audit({
    'a.fx': '#ifdef FOO\nfloat Alt2(float x) { return x; }\n#endif',
    'b.fx': 'float Alt2(float x) { return x; }',
  });
  check(kindsOf(fg, 'Alt2').includes('dup-function'), 'C: one unguarded copy makes the set a normal dup');

  // --- D: identical samplers of the same texture
  const fh = audit({
    'a.fx': 'texture T2 <source="s.png";>;\nsampler SA { Texture = T2; AddressU = CLAMP; };\nsampler SB { Texture = T2; AddressU = CLAMP; };',
  });
  check(fh.some((f) => f.kind === 'dup-sampler' && f.name === 'SB'), 'D: identical-state samplers flagged');
  const fi = audit({
    'a.fx': 'texture T3 <source="s.png";>;\nsampler SC { Texture = T3; AddressU = CLAMP; };\nsampler SD { Texture = T3; AddressU = MIRROR; };',
  });
  check(fi.filter((f) => f.kind === 'dup-sampler').length === 0, 'D: different-state samplers not flagged');

  // --- D negative: preprocessor-guarded identical samplers are alternatives,
  //     never simultaneously live (R7 regression: Barbatos bb_mv.fxh declares
  //     sFlow/sConfidence per motion provider inside #elif branches and in
  //     different namespaces — flagging them was a false positive)
  const fi2 = audit({
    'a.fx': `texture T4 <source="s.png";>;
#if MODE == 1
namespace A { sampler SG { Texture = T4; AddressU = CLAMP; }; }
#elif MODE == 2
namespace B { sampler SG { Texture = T4; AddressU = CLAMP; }; }
#endif
float4 PS() : COLOR { return 0; }`,
  });
  check(fi2.filter((f) => f.kind === 'dup-sampler').length === 0, 'D: #if-guarded identical samplers not flagged');
  check((fi2.guardedSamplerSkips ?? 0) === 2, `D: guarded sampler skips counted (got ${fi2.guardedSamplerSkips})`);

  // --- E: texture consolidation candidate (info)
  const fj = audit({
    'a.fx': 'texture TexA { Width = 512; Height = 512; Format = RGBA8; };\ntexture TexB { Width = 512; Height = 512; Format = RGBA8; };',
  });
  check(fj.some((f) => f.kind === 'texture-consolidation-candidate' && f.name === 'TexB'), 'E: identical-shape textures flagged as info');
  const fk = audit({
    'a.fx': 'texture TexC { Width = 512; Height = 512; Format = RGBA8; };\ntexture TexD { Width = 512; Height = 512; Format = RGBA16F; };',
  });
  check(fk.filter((f) => f.kind === 'texture-consolidation-candidate').length === 0, 'E: different format not flagged');
  const fl = audit({
    'a.fx': 'texture TexE : COLOR { Width = 512; Height = 512; Format = RGBA8; };\ntexture TexF { Width = 512; Height = 512; Format = RGBA8; };',
  });
  check(fl.filter((f) => f.kind === 'texture-consolidation-candidate').length === 0, 'E: semantic-bound texture exempt');
  const fm = audit({
    'a.fx': 'texture TexG < pooled = true; > { Width = 512; Height = 512; Format = RGBA8; };\ntexture TexH < pooled = true; > { Width = 512; Height = 512; Format = RGBA8; };',
  });
  check(fm.filter((f) => f.kind === 'texture-consolidation-candidate').length === 0, 'E: pooled texture exempt');

  // --- vertex boilerplate note
  const fv = audit({
    'a.fx': 'void PostProcessVS(in uint id : SV_VertexID, out float4 pos : SV_Position) { pos.x = (id == 2) ? 3.0 : -1.0; pos.y = (id == 1) ? 3.0 : -1.0; pos.zw = float2(0, 1); }',
    'b.fx': 'void PostProcessVS(in uint id : SV_VertexID, out float4 pos : SV_Position) { pos.x = (id == 2) ? 3.0 : -1.0; pos.y = (id == 1) ? 3.0 : -1.0; pos.zw = float2(0, 1); }',
  });
  check(fv.some((f) => f.kind === 'dup-function' && f.name === 'PostProcessVS' && f.detail.includes('boilerplate')), 'A: vertex boilerplate noted in detail');

  // --- helpers
  check(normalizeFunction({ name: 'F', returnType: 'float3', params: 'float3 c', body: '{ return c; }' }) === 'F|float3|float3 c|{ return c; }', 'helpers: normalize format (name-keyed)');
  check(conditionalRegions('#if 1\nfloat f() { return 0; }\n#endif').length === 1, 'helpers: one conditional region');
  check(conditionalRegions('float f() { return 0; }').length === 0, 'helpers: no conditional regions');
  check(functionBody(stripComments('float f() { return 7; }'), parseFile(stripComments('float f() { return 7; }'), 'x.fx').functions[0]).includes('7'), 'helpers: body extraction');

  // --- F: dead textures
  const fna = audit({
    'a.fx': `texture Dead1 { Width = 256; Height = 256; Format = RGBA8; };
float4 PS() : COLOR { return 0; }`,
  });
  check(fna.some((f) => f.kind === 'texture-dead' && f.name === 'Dead1'), 'F: never-referenced texture flagged dead');
  const fnb = audit({
    'a.fx': `texture Live1 { Width = 256; Height = 256; Format = RGBA8; };
sampler SL { Texture = Live1; };
float4 PS() : COLOR { return tex2D(SL, 0); }`,
  });
  check(fnb.filter((f) => f.kind === 'texture-dead').length === 0, 'F: sampled texture alive');
  const fnc = audit({
    'a.fx': `texture Live2 { Width = 256; Height = 256; Format = RGBA8; };
float4 PS_RT() : COLOR { return 0; }
technique T < ui_label="t"; > { pass P { RenderTarget = Live2; VertexShader = PS_RT; PixelShader = PS_RT; } }`,
  });
  check(fnc.filter((f) => f.kind === 'texture-dead').length === 0, 'F: render-target texture alive');
  const fnd = audit({
    'a.fx': `texture Dead2 < source="unused.png"; > { Width = 256; Height = 256; };
float4 PS2() : COLOR { return 0; }`,
  });
  check(fnd.some((f) => f.kind === 'texture-dead' && f.name === 'Dead2' && f.detail.includes('source')), 'F: dead source-bound texture flagged with source note');
  const fne = audit({
    'a.fx': `#define SAMPLER_DEF sampler S { Texture = Dead3; }
texture Dead3 { Width = 256; Height = 256; };
float4 PS3() : COLOR { return 0; }`,
  });
  check(fne.filter((f) => f.kind === 'texture-dead').length === 0, 'F: macro-name collision conservatively keeps alive');
  const fnf = audit({
    'a.fx': `texture semantic1 : DEPTH { Width = 256; Height = 256; };
float4 PS4() : COLOR { return 0; }`,
  });
  check(fnf.filter((f) => f.kind === 'texture-dead').length === 0, 'F: semantic-bound texture exempt from dead check');

  // --- determinism probe
  const det = {
    'a.fx': 'float D1(float x) { return x; } float D2(float x) { return x; }',
    'b.fx': 'float D1(float x) { return x; } float D2(float x) { return x; }',
  };
  check(JSON.stringify(audit(det)) === JSON.stringify(audit(det)), 'determinism: identical inputs produce identical findings');

  return { pass: failed.length === 0, total, failed };
}

// ------------------------------------------------------------------ tree run --
function main(): number {
  const { exceptGroups, onlyGroup } = parseArgs();
  const cfg = loadConfigs(undefined);
  const groups = discoverGroups(cfg).filter((g) => !exceptGroups.has(g.name));
  if (onlyGroup !== null) {
    const g = groups.find((x) => x.name === onlyGroup);
    if (!g) {
      console.error(`error: group '${onlyGroup}' not found`);
      return 2;
    }
    groups.length = 0;
    groups.push(g);
  }

  // --- pass 1: resolve module files per group, parse once
  const groupModules = new Map<string, string[]>();
  const parsed = new Map<string, ParsedModule>();
  const strippedCache = new Map<string, string>();
  const strippedOf = (f: string): string => {
    let t = strippedCache.get(f);
    if (t === undefined) {
      t = stripComments(readFileText(f));
      strippedCache.set(f, t);
    }
    return t;
  };
  let functionTotal = 0;
  let textureTotal = 0;
  let samplerTotal = 0;
  for (const g of groups) {
    const graph = buildDependencyGraph(g, cfg.effectSearchPaths, cfg.textureSearchPaths);
    const files: string[] = [];
    for (const [file] of graph.modules) files.push(file);
    groupModules.set(g.name, files);
    for (const f of files) {
      if (!parsed.has(f)) parsed.set(f, parseFile(strippedOf(f), f));
      const mod = parsed.get(f);
      if (mod) {
        functionTotal += mod.functions.length;
        textureTotal += mod.textures.length;
        samplerTotal += mod.samplers.length;
      }
    }
  }

  // --- pass 2: audit per group
  const findings: DupFinding[] = [];
  let guardedSamplerSkips = 0;
  for (const [groupName, files] of groupModules) {
    const result = auditGroupDuplicates(
      groupName,
      files,
      parsed,
      strippedOf,
      (f) => path.relative(cfg.codebaseRoot, f),
    );
    findings.push(...result);
    guardedSamplerSkips += result.guardedSamplerSkips ?? 0;
  }

  // --- emit (sorted for determinism)
  const order: Record<FindingKind, number> = {
    'dup-function': 0,
    'dup-function-stateful': 1,
    'dup-function-cond': 2,
    'dup-sampler': 3,
    'texture-consolidation-candidate': 4,
    'texture-dead': 5,
  };
  findings.sort((a, b) =>
    order[a.kind] - order[b.kind] ||
    a.group.localeCompare(b.group) ||
    a.file.localeCompare(b.file) ||
    a.line - b.line ||
    a.name.localeCompare(b.name));

  console.log(`== audit-duplicate-code ==`);
  console.log(`groups scanned: ${groups.length}${exceptGroups.size ? ` (excluded: ${[...exceptGroups].sort().join(', ')})` : ''}`);
  console.log(`functions parsed: ${functionTotal}; textures: ${textureTotal}; samplers: ${samplerTotal}`);
  const byKind = new Map<FindingKind, DupFinding[]>();
  for (const f of findings) {
    const arr = byKind.get(f.kind) ?? [];
    arr.push(f);
    byKind.set(f.kind, arr);
  }
  for (const kind of Object.keys(order) as FindingKind[]) {
    const list = byKind.get(kind) ?? [];
    console.log(`\n-- ${kind}: ${list.length}`);
    for (const f of list) console.log(`   [${f.group}] ${f.file}:${f.line} ${f.name} (x${f.copies}) — ${f.detail}`);
  }
  if (guardedSamplerSkips > 0) {
    console.log(`dup-sampler: ${guardedSamplerSkips} guarded sampler declaration(s) skipped (preprocessor alternatives — never simultaneously live)`);
  }
  console.log(`\nsummary: ${findings.length} finding(s) across ${byKind.size} kind(s)`);
  return 0;
}

// ------------------------------------------------------------------- driver --
// Guard: only run when executed directly. Importing this module (e.g. from a
// test or another audit) must NOT trigger the tree run nor process.exit().
if (import.meta.main) {
  const selfTest = process.argv.slice(2).includes('--self-test');
  if (selfTest) {
    const r = runSelfTest();
    console.log(`self-test: ${r.total} assertions, ${r.failed.length} failed`);
    for (const f of r.failed) console.log(`  FAIL: ${f}`);
    process.exit(r.pass ? 0 : 1);
  } else {
    process.exit(main());
  }
}
