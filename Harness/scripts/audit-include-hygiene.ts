/**
 * audit-include-hygiene.ts — tree-wide #include hygiene audit
 * (requirement 10 support: dead/duplicate include detection; hardening round 5).
 *
 * Reuses the harness's own FX parser (fxlang.ts) and dependency resolution
 * (deps.ts resolveInclude) so include scanning and path resolution are
 * exactly as authoritative as the harness dependency gates.
 *
 * Audits:
 *   A. include-unused     : a #include in an EFFECT translation unit (.fx)
 *                           whose header's exported symbol surface (own
 *                           textures/samplers/storage/uniforms/functions/
 *                           techniques/structs + #define macros + the
 *                           TRANSITIVE surface of the header's own includes)
 *                           is referenced NOWHERE in the translation unit's
 *                           post-inclusion text: the effect's own text PLUS
 *                           the texts of all its other included headers
 *                           (siblings — a sibling header may call symbols
 *                           from another sibling's include, e.g.
 *                           GaussianBlurBounds.fxh calling BlendDifference
 *                           from BlendingModes.fxh). Removing such an
 *                           include cannot change the effect's meaning.
 *                           Header TUs (.fxh) are deliberately EXCLUDED from
 *                           class A: a header's include can be load-bearing
 *                           for its OTHER includers (they may rely on the
 *                           transitive symbols), so per-TU analysis is
 *                           unsound there and would be a non-conservative
 *                           false positive.
 *                           Headers with an EMPTY detectable surface are
 *                           never flagged: the parser cannot see multi-line
 *                           backslash-continued macro bodies, so an empty
 *                           surface does not prove the header contributes
 *                           nothing (the DropShadow DROPSHADOW_SUMMONING
 *                           false positive from round 5).
 *   B. include-duplicate  : the same header is #included more than once by
 *                           the same translation unit AND the header is
 *                           guarded (#pragma once, or the classic
 *                           #ifndef X / #define X wrapper) — only then is
 *                           the second inclusion provably redundant text.
 *                           Unguarded mode-switched multi-include headers
 *                           (no guard; per-mode #if(MODE == n) sections with
 *                           a trailing #undef; e.g. CobraFX CobraUtility.fxh)
 *                           legitimately expand DIFFERENT content per
 *                           inclusion and are never flagged. Transitive
 *                           re-inclusion via other headers is the normal
 *                           guard-by-convention pattern and is NOT flagged.
 *
 * Conservative guards (documented, deliberate):
 *   - Token pasting: if the includer OR any transitive header of the include
 *     contains `##`, class A is skipped for that include (macro-pasted
 *     symbols are invisible to word scans; a header macro body like
 *     `name##_suffix` can manufacture references the scan cannot see).
 *   - Unresolvable includes are skipped (missing-include integrity is already
 *     gated by `harness validate` and audit-unused-assets).
 *   - Headers with zero detectable surface are reported with an explicit
 *     "empty surface" note (side-effect-only includes do not exist in
 *     ReShade FX, but the note keeps the finding honest).
 *   - Self-includes and include cycles are handled (transitive surface is
 *     computed with a visited set).
 *   - A header's own #include of itself through a cycle contributes no
 *     symbols of its own twice; surface sets are de-duplicated by name.
 *
 * Usage:
 *   bun scripts/audit-include-hygiene.ts                 tree audit (all groups)
 *   bun scripts/audit-include-hygiene.ts --except NAME   exclude a group (repeatable)
 *   bun scripts/audit-include-hygiene.ts --group NAME    restrict to one group
 *   bun scripts/audit-include-hygiene.ts --self-test     deterministic assertion suite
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
import { resolveInclude, buildDependencyGraph } from '../tools/harness/src/deps.ts';
import { readFileText } from '../tools/harness/src/util.ts';
import { stripComments, scanIncludes, collectDefines, parseFile } from '../tools/harness/src/fxlang.ts';
import type { FxModule as ParsedModule } from '../tools/harness/src/types.ts';

// ---------------------------------------------------------------- arguments --
// Parsed inside main(), never at module top level (import-safety convention).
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
      console.error('usage: audit-include-hygiene.ts [--except NAME]... [--group NAME] [--self-test]');
      process.exit(2);
    }
  }
  return { exceptGroups, onlyGroup };
}

// ------------------------------------------------------------------ helpers --
const escapeRe = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/** Exported symbol surface of one header: declared resource/object/function
 *  names, struct names, macro names (object-like AND function-like).
 *  Deterministic and sorted.
 *
 *  Function-like macros matter: collectDefines deliberately skips them (it
 *  resolves VALUES), but a function-like macro's NAME is still an exported
 *  symbol whose use keeps an include alive (R7 regression: Barbatos
 *  bb_common.fxh exports GetColor(c)/GetLod(s,c)/fmod(x,y) — a header-only
 *  surface count of 4 produced a false include-unused for BaBa_VividTone.fx,
 *  whose only use of the header is the GetColor call). Token-pasted uses
 *  remain invisible to word scans; the `##` conservative skip in the TU
 *  audit still applies independently of the surface contents. */
export function headerSurface(strippedText: string, mod: ParsedModule | null): Set<string> {
  const names = new Set<string>();
  if (mod) {
    for (const t of mod.textures) names.add(t.name);
    for (const s of mod.samplers) names.add(s.name);
    for (const st of mod.storage) names.add(st.name);
    for (const u of mod.uniforms) names.add(u.name);
    for (const f of mod.functions) names.add(f.name);
    for (const t of mod.techniques) names.add(t.name);
  }
  for (const m of strippedText.matchAll(/\bstruct\s+([A-Za-z_]\w*)/g)) names.add(m[1]);
  for (const [k] of collectDefines(strippedText)) names.add(k);
  // Function-like macro names (collectDefines skips them by design).
  for (const m of strippedText.matchAll(/^\s*#\s*define\s+([A-Za-z_]\w*)\s*\(/gm)) names.add(m[1]);
  return names;
}

/** Word-boundary reference count of any surface name in the includer text. */
export function surfaceUsedIn(surface: Set<string>, includerText: string): string | null {
  for (const name of surface) {
    const re = new RegExp(`\\b${escapeRe(name)}\\b`);
    if (re.test(includerText)) return name;
  }
  return null;
}

/** True when a header is include-guarded (#pragma once or classic
 *  #ifndef X / #define X wrapper). Only guarded headers may be flagged by
 *  class B: unguarded headers may expand different content per inclusion. */
export function isGuardedHeader(strippedHeaderText: string): boolean {
  if (strippedHeaderText.includes('#pragma once')) return true;
  // classic guard: an #ifndef NAME appearing before any #define NAME
  const ifndef = /#\s*ifndef\s+([A-Za-z_]\w*)/.exec(strippedHeaderText);
  if (ifndef) {
    const define = new RegExp(`#\\s*define\\s+${escapeRe(ifndef[1])}\\b`).exec(strippedHeaderText);
    if (define) return true;
  }
  return false;
}

export type FindingKind = 'include-unused' | 'include-duplicate';

export interface IncludeFinding {
  group: string;
  file: string; // codebase-relative
  line: number;
  name: string; // include path as written
  kind: FindingKind;
  detail: string;
}

interface HygieneContext {
  /** resolved abs path -> stripped text */
  stripped: Map<string, string>;
  /** resolved abs path -> parsed module */
  parsed: Map<string, string>; // path -> parse failure marker ('ok' | error text)
  modules: Map<string, ParsedModule>;
  searchPaths: string[];
  relOf: (f: string) => string;
}

/** Resolve a header and load (cache) its stripped text + module. In-memory
 *  sources take precedence (self-test fixtures, already-loaded group
 *  modules); the filesystem is consulted otherwise. */
function loadHeader(ctx: HygieneContext, includePath: string, includerDir: string): string | null {
  const direct = path.join(includerDir, includePath);
  if (ctx.stripped.has(direct)) return direct;
  const resolved = resolveInclude(includePath, includerDir, ctx.searchPaths);
  if (resolved === null || !fs.existsSync(resolved)) return null;
  if (!ctx.stripped.has(resolved)) {
    const text = stripComments(readFileText(resolved));
    ctx.stripped.set(resolved, text);
    try {
      ctx.modules.set(resolved, parseFile(text, resolved));
      ctx.parsed.set(resolved, 'ok');
    } catch (e) {
      ctx.parsed.set(resolved, `parse error: ${(e as Error).message}`);
    }
  }
  return resolved;
}

/** Transitive surface of a header (own surface + all nested includes'
 *  surfaces), cycle-safe. Returns null when the header cannot be loaded.
 *  Also reports whether any header in the closure uses token pasting (`##`). */
export function transitiveSurface(
  ctx: HygieneContext,
  absPath: string,
  seen: Set<string> = new Set(),
): { surface: Set<string>; tokenPasting: boolean } | null {
  if (seen.has(absPath)) return { surface: new Set(), tokenPasting: false };
  seen.add(absPath);
  const text = ctx.stripped.get(absPath);
  if (text === undefined) return null;
  const surface = headerSurface(text, ctx.modules.get(absPath) ?? null);
  let tokenPasting = text.includes('##');
  for (const inc of scanIncludes(text)) {
    const abs = loadHeader(ctx, inc.path, path.dirname(absPath));
    if (abs === null) continue;
    const sub = transitiveSurface(ctx, abs, seen);
    if (sub === null) continue;
    for (const n of sub.surface) surface.add(n);
    if (sub.tokenPasting) tokenPasting = true;
  }
  return { surface, tokenPasting };
}

/** Collect the set of header paths reachable from `start` via its includes
 *  (excluding `start` itself unless reachable via a cycle). Cycle-safe. */
function collectClosure(ctx: HygieneContext, start: string, out: Set<string> = new Set(), seen = new Set<string>()): Set<string> {
  if (seen.has(start)) return out;
  seen.add(start);
  const text = ctx.stripped.get(start);
  if (text === undefined) return out;
  for (const inc of scanIncludes(text)) {
    const abs = loadHeader(ctx, inc.path, path.dirname(start));
    if (abs === null) continue;
    out.add(abs);
    collectClosure(ctx, abs, out, seen);
  }
  return out;
}

export function auditTuIncludes(
  group: string,
  absFile: string,
  relFile: string,
  ownText: string,
  mod: ParsedModule,
  ctx: HygieneContext,
): IncludeFinding[] {
  const findings: IncludeFinding[] = [];
  const isIncluderHeader = absFile.endsWith('.fxh');
  const includerDir = path.dirname(absFile);
  // TU-level closure (all reachable headers) for the post-inclusion usage scan.
  const tuClosure = collectClosure(ctx, absFile);
  const seenDirect = new Map<string, { line: number }>();
  for (const inc of mod.includes) {
    const resolved = loadHeader(ctx, inc.path, includerDir);
    if (resolved === null) continue; // missing includes are another gate's job
    const headerText = ctx.stripped.get(resolved) ?? '';
    // B: direct duplicates — only provably redundant for GUARDED headers
    // (unguarded mode-switched headers expand different content per include).
    const prev = seenDirect.get(inc.path);
    if (prev) {
      if (isGuardedHeader(headerText)) {
        findings.push({
          group, file: relFile, line: inc.line, name: inc.path, kind: 'include-duplicate',
          detail: `duplicate #include of '${inc.path}' (first at line ${prev.line}) — header is include-guarded, so the second inclusion is provably redundant text`,
        });
      }
      continue;
    }
    seenDirect.set(inc.path, { line: inc.line });
    // A: unused — effects only (a header's include can be load-bearing for
    // its other includers via transitive symbols)
    if (isIncluderHeader) continue;
    const ts = transitiveSurface(ctx, resolved);
    if (ts === null) continue;
    if (ts.surface.size === 0) continue; // empty detectable surface: the parser cannot see backslash-continued macro bodies — never claim provable absence
    if (ownText.includes('##') || ts.tokenPasting) continue; // pasted references are invisible to word scans
    // Post-inclusion usage scan: the effect's own text PLUS the texts of all
    // sibling headers (headers reachable from the TU, excluding this include's
    // own subtree — siblings resolve their own references via their own
    // includes, so references inside them cannot depend on THIS include... they
    // can only be satisfied by it if the sibling lacks its own binding, which
    // compile-wise is impossible: every reference in the final TU resolves
    // through SOME include; if a sibling references H's symbol without
    // including H, then THIS include IS load-bearing and the scan over the
    // sibling text will find the reference and suppress the finding).
    const subtree = new Set<string>();
    collectClosure(ctx, resolved, subtree);
    let scanText = ownText;
    for (const h of tuClosure) {
      if (h === resolved || subtree.has(h)) continue;
      scanText += '\n' + (ctx.stripped.get(h) ?? '');
    }
    // The include line itself never contains surface symbols (only the path),
    // so no self-exclusion is needed.
    const hit = surfaceUsedIn(ts.surface, scanText);
    if (hit === null) {
      findings.push({
        group, file: relFile, line: inc.line, name: inc.path, kind: 'include-unused',
        detail: `#include '${inc.path}' is unused: none of its ${ts.surface.size} exported symbol(s) (own + transitive) is referenced anywhere in this translation unit's post-inclusion text (effect + all sibling headers) — removal cannot change the effect's meaning`,
      });
    }
  }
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

  const makeCtx = (files: Record<string, string>): HygieneContext => {
    const stripped = new Map<string, string>();
    const modules = new Map<string, ParsedModule>();
    const parsed = new Map<string, string>();
    for (const [f, src] of Object.entries(files)) {
      const s = stripComments(src);
      stripped.set(f, s);
      modules.set(f, parseFile(s, f));
      parsed.set(f, 'ok');
    }
    return {
      stripped, parsed, modules,
      searchPaths: [],
      relOf: (f) => f,
    };
  };

  const run = (files: Record<string, string>): IncludeFinding[] => {
    const ctx = makeCtx(files);
    const out: IncludeFinding[] = [];
    for (const [f] of Object.entries(files)) {
      const mod = ctx.modules.get(f);
      if (!mod) continue;
      out.push(...auditTuIncludes('T', f, f, ctx.stripped.get(f)!, mod, ctx));
    }
    return out;
  };

  // --- A: header symbols referenced -> used
  const fa = run({
    'util.fxh': 'float3 Tone(float3 c) { return c * 2.0; }',
    'a.fx': `#include "util.fxh"
float4 PS() : COLOR { return Tone(1); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fa.length === 0, `A: used include stays silent (got ${JSON.stringify(fa.map((f) => f.kind))})`);

  // --- A: header fully unreferenced -> include-unused (transitive symbols count)
  const fb = run({
    'deep.fxh': 'float3 DeepHelper(float3 c) { return c; }',
    'util.fxh': `#include "deep.fxh"\nfloat3 UnusedHelper(float3 c) { return c; }`,
    'a.fx': `#include "util.fxh"
float4 PS() : COLOR { return 0; }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fb.filter((f) => f.kind === 'include-unused' && f.file === 'a.fx').length === 1, `A: unused include flagged (got ${JSON.stringify(fb)})`);
  check(fb.find((f) => f.file === 'a.fx')?.detail.includes('2 exported') === true, 'A: transitive surface counted (2 symbols)');

  // --- A: macro-only surface counts (define used by includer)
  const fc = run({
    'defs.fxh': '#define SCALE 2.0',
    'a.fx': `#include "defs.fxh"
float4 PS() : COLOR { return SCALE; }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fc.length === 0, 'A: macro-only surface used -> silent');

  // --- A: function-like macro export keeps the include alive (R7
  //     BaBa_VividTone regression: the header's ONLY live export is the
  //     function-like macro GetColor(c); collectDefines skips it by design,
  //     so the surface must pick the name up explicitly)
  const fc2 = run({
    'common.fxh': `#pragma once
#define GetColor(c) tex2Dlod(BackBuffer, float4((c).xy, 0.0, 0.0))
#define PI 3.1415927`,
    'a.fx': `#include "common.fxh"
float4 PS(float2 uv : TEXCOORD) : COLOR { return GetColor(uv); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fc2.filter((f) => f.kind === 'include-unused').length === 0,
    `A: function-like macro export keeps include alive (got ${JSON.stringify(fc2)})`);

  // --- A: function-like macro is the counted symbol when everything else is
  //     unreferenced — the include IS flagged, and the message names the
  //     macro in the symbol count (guards the count arithmetic itself)
  const fc3 = run({
    'common.fxh': `#pragma once
#define GetColor(c) tex2Dlod(BackBuffer, float4((c).xy, 0.0, 0.0))
#define PI_UNUSED 3.1415927`,
    'a.fx': `#include "common.fxh"
float4 PS(float2 uv : TEXCOORD) : COLOR { return 0; }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fc3.filter((f) => f.kind === 'include-unused').length === 1,
    `A: function-like macro counted in unused surface (got ${JSON.stringify(fc3)})`);
  check(fc3.find((f) => f.kind === 'include-unused')?.detail.includes('2 exported') === true,
    'A: function-like macro included in export count');

  // --- A: token pasting in transitive header macro body -> conservative skip
  const fd = run({
    'defs.fxh': '#define MAKE(name) name##_fn',
    'a.fx': `#include "defs.fxh"
#define BUILT MAKE(foo)
float4 PS() : COLOR { return 0; }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fd.length === 0, 'A: token pasting in transitive header conservatively skipped');

  // --- A: header TU includes are never class-A flagged (load-bearing for
  // other includers); guarded duplicates in headers still are
  const fd2 = run({
    'd.fxh': '#pragma once\nfloat3 D() { return 0; }',
    'b.fxh': `#include "d.fxh"
#include "d.fxh"
float3 B() { return D(); }`,
    'a.fx': `#include "b.fxh"
float4 PS() : COLOR { return B(); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fd2.filter((f) => f.kind === 'include-unused').length === 0, `A: header TU exempt from unused class (got ${JSON.stringify(fd2)})`);
  check(fd2.filter((f) => f.kind === 'include-duplicate' && f.file === 'b.fxh').length === 1, 'B: guarded duplicate in header still flagged');

  // --- B: direct duplicate include (guarded header only)
  const fe = run({
    'util.fxh': '#pragma once\nfloat3 Helper(float3 c) { return c; }',
    'a.fx': `#include "util.fxh"
#include "util.fxh"
float4 PS() : COLOR { return Helper(1); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fe.filter((f) => f.kind === 'include-duplicate').length === 1, `B: guarded duplicate include flagged once (got ${JSON.stringify(fe.map((f) => f.kind))})`);
  check(fe.find((f) => f.kind === 'include-duplicate')?.line === 2, 'B: duplicate reported at the second include');

  // --- B negative: UNGUARDED header duplicate — may be mode-switched, silent
  const fe2 = run({
    'util.fxh': 'float3 Helper(float3 c) { return c; }',
    'a.fx': `#include "util.fxh"
#include "util.fxh"
float4 PS() : COLOR { return Helper(1); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fe2.filter((f) => f.kind === 'include-duplicate').length === 0, `B: unguarded duplicate stays silent (got ${JSON.stringify(fe2.map((f) => f.kind))})`);

  // --- B negative: diamond include (a->b->d, a->c->d) is NOT a direct duplicate
  const ff = run({
    'd.fxh': '#define DVAL 1.0',
    'b.fxh': '#include "d.fxh"',
    'c.fxh': '#include "d.fxh"',
    'a.fx': `#include "b.fxh"
#include "c.fxh"
float4 PS() : COLOR { return DVAL; }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(ff.filter((f) => f.kind === 'include-duplicate').length === 0, `B: diamond include not flagged (got ${JSON.stringify(ff)})`);
  // d.fxh is used (DVAL referenced through b's transitive surface), b and c
  // each have empty own surface but DVAL comes from d transitively -> used
  check(ff.filter((f) => f.kind === 'include-unused').length === 0, `A: transitive macro use keeps includes alive (got ${JSON.stringify(ff)})`);

  // --- A: cycle-safe transitive surface
  const fg = run({
    'x.fxh': '#include "y.fxh"\nfloat3 X() { return 0; }',
    'y.fxh': '#include "x.fxh"\nfloat3 Y() { return 0; }',
    'a.fx': `#include "x.fxh"
float4 PS() : COLOR { return X(); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fg.length === 0, 'A: include cycles handled without hang/false positive');

  // --- A negative: sibling-header usage suppresses (the R5-2e
  // ATMOSPHERE/BlendingModes false-positive shape: a sibling header calls
  // BlendDifference which only the flagged include provides)
  const fj2 = run({
    'blend.fxh': '#pragma once\nfloat3 BlendDifference(float3 a, float3 b) { return abs(a - b); }',
    'blur.fxh': '#pragma once\n#include "blend.fxh"\nfloat3 BlurWithDiff(float3 a, float3 b) { return BlendDifference(a, b); }',
    'a.fx': `#include "blend.fxh"
#include "blur.fxh"
float4 PS() : COLOR { return 0; }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fj2.filter((f) => f.kind === 'include-unused' && f.name === 'blend.fxh').length === 0, `A: sibling-header usage suppresses the PROVIDER include (got ${JSON.stringify(fj2)})`);
  check(fj2.filter((f) => f.kind === 'include-unused' && f.name === 'blur.fxh').length === 1, 'A: the genuinely-unused sibling include (effect never calls BlurWithDiff) is still flagged');

  // --- A negative: empty-surface header never flagged (multi-line macro
  // bodies are invisible to the parser — the DropShadow false-positive shape)
  const fk2 = run({
    'empty.fxh': '#pragma once\n',
    'a.fx': `#include "empty.fxh"
float4 PS() : COLOR { return 0; }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(fk2.filter((f) => f.kind === 'include-unused').length === 0, `A: empty-surface header never flagged (got ${JSON.stringify(fk2.map((f) => f.kind))})`);

  // --- determinism probe
  const detFiles = {
    'u.fxh': 'float3 H(float3 c) { return c; }',
    'a.fx': `#include "u.fxh"\nfloat4 PS() : COLOR { return 0; }\ntechnique T { pass P { PixelShader = PS; } }`,
  };
  check(JSON.stringify(run(detFiles)) === JSON.stringify(run(detFiles)), 'determinism: identical inputs produce identical findings');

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

  const ctx: HygieneContext = {
    stripped: new Map(),
    parsed: new Map(),
    modules: new Map(),
    searchPaths: cfg.effectSearchPaths,
    relOf: (f) => path.relative(cfg.codebaseRoot, f),
  };

  const findings: IncludeFinding[] = [];
  let tuCount = 0;
  let includeCount = 0;
  for (const g of groups) {
    const graph = buildDependencyGraph(g, cfg.effectSearchPaths, cfg.textureSearchPaths);
    for (const [file] of graph.modules) {
      if (!ctx.stripped.has(file)) {
        const text = stripComments(readFileText(file));
        ctx.stripped.set(file, text);
        try {
          ctx.modules.set(file, parseFile(text, file));
          ctx.parsed.set(file, 'ok');
        } catch (e) {
          ctx.parsed.set(file, `parse error: ${(e as Error).message}`);
        }
      }
      const mod = ctx.modules.get(file);
      if (!mod) continue;
      tuCount++;
      includeCount += mod.includes.length;
      const relFile = path.relative(cfg.codebaseRoot, file);
      findings.push(...auditTuIncludes(
        g.name,
        file,
        relFile,
        ctx.stripped.get(file)!,
        mod,
        ctx,
      ));
    }
  }

  // --- emit (sorted for determinism)
  const order: Record<FindingKind, number> = { 'include-unused': 0, 'include-duplicate': 1 };
  findings.sort((a, b) =>
    order[a.kind] - order[b.kind] ||
    a.group.localeCompare(b.group) ||
    a.file.localeCompare(b.file) ||
    a.line - b.line ||
    a.name.localeCompare(b.name));

  console.log(`== audit-include-hygiene ==`);
  console.log(`groups scanned: ${groups.length}${exceptGroups.size ? ` (excluded: ${[...exceptGroups].sort().join(', ')})` : ''}`);
  console.log(`translation units: ${tuCount}; include directives: ${includeCount}`);
  const byKind = new Map<FindingKind, IncludeFinding[]>();
  for (const f of findings) {
    const arr = byKind.get(f.kind) ?? [];
    arr.push(f);
    byKind.set(f.kind, arr);
  }
  for (const kind of Object.keys(order) as FindingKind[]) {
    const list = byKind.get(kind) ?? [];
    console.log(`\n-- ${kind}: ${list.length}`);
    for (const f of list) console.log(`   [${f.group}] ${f.file}:${f.line} ${f.name} — ${f.detail}`);
  }
  console.log(`\nsummary: ${findings.length} finding(s) across ${byKind.size} kind(s)`);
  return 0;
}

// ------------------------------------------------------------------- driver --
// Guard: only run when executed directly. Importing this module must NOT
// trigger the tree run nor process.exit().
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
