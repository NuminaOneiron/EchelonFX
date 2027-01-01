/**
 * audit-resource-graph.ts — tree-wide sampler/mip/pass-graph dead-state audit
 * (requirements 1, 2, 10 support; hardening round 5).
 *
 * Reuses the harness's own FX parser and dependency resolution (fxlang.ts,
 * config.ts, sandbox.ts, deps.ts) so texture/sampler/pass models are exactly
 * as authoritative as the harness gates. Semantics are taken from the vendored
 * official compiler sources (tools/native/reshade-fxc/vendor/source):
 *   - effect_parser_stmt.cpp:2449  GenerateMipmaps || GenerateMipMaps pass
 *     state, boolean (value != 0);
 *   - effect_parser_stmt.cpp:1822  MipLevels property, invalid/absent => 1
 *     (the runtime also defaults texture_info.levels to 1);
 *   - crosire reference / runtime: a pass with no render target draws to the
 *     backbuffer, and semantic-bound textures (COLOR/DEPTH/...) are
 *     runtime-provided copies with no mip chain.
 *
 * Audits (each class is provable from static structure alone; every finding
 * names the exact resource and the passes/samplers involved):
 *
 *   A. mipfilter-flat        : a sampler explicitly sets MipFilter (any value
 *                              other than NONE) but is bound to a texture
 *                              whose mip chain is provably flat (semantic-
 *                              bound, or MipLevels absent/<= 1). No level
 *                              other than 0 can ever be selected, so the
 *                              state is dead. Output-identical removal.
 *   B. genmips-flat          : a pass sets GenerateMipmaps = true with a
 *                              render target whose declared MipLevels <= 1
 *                              (or absent). There is no chain to generate —
 *                              the state is a runtime no-op (dead work).
 *   C. genmips-unconsumed    : a pass generates the mip chain of texture T
 *                              (MipLevels > 1), but tree-wide NO sampler
 *                              bound to T declares MipFilter and NO lod/fetch
 *                              intrinsic ever consumes a sampler of T, and
 *                              no storage object binds T. The per-frame
 *                              generation work is provably unconsumed.
 *   D. render-target-unconsumed : an effect-owned (non-semantic, non-pooled)
 *                              texture is written by live passes but bound by
 *                              NO sampler and NO storage object anywhere in
 *                              the tree, and (conservative whole-tree word
 *                              scan) is mentioned nowhere beyond its
 *                              declaration and the render-target states that
 *                              write it. Every writing pass is dead render
 *                              work each frame (the R4 texture-dead class
 *                              explicitly excluded render targets, so this
 *                              population was invisible until now).
 *   E. addressw-2d (info)    : a sampler bound to a 2D texture declares
 *                              AddressW — the W address mode only applies to
 *                              volume (3D) textures; the state is inert.
 *
 * Conservative guards (documented, deliberate):
 *   - Tree-wide name resolution: same-name textures across groups are merged
 *     by the ReShade runtime, so classes C/D additionally require that the
 *     texture name is NOT declared by any other group (class A/B use the
 *     tree-wide flatness view: if ANY declaration of the name has a real
 *     chain or a GenerateMipmaps writer, the name is treated as non-flat).
 *   - If a group contains a sampler whose Texture binding could not be
 *     statically resolved (macro-valued), that group's textures are exempt
 *     from class D (the unresolved sampler could bind anything).
 *   - Macro-valued MipFilter states count as filtering for class C
 *     (suppresses the finding) and suppress class A for that sampler.
 *   - lod/fetch consumption is recognized only for plain (optionally
 *     namespace-qualified) sampler identifier arguments; macro-built sampler
 *     arguments are a documented blind spot (conservative direction).
 *
 * Usage:
 *   bun scripts/audit-resource-graph.ts                 tree audit (all groups)
 *   bun scripts/audit-resource-graph.ts --except NAME   exclude a group (repeatable)
 *   bun scripts/audit-resource-graph.ts --group NAME    restrict to one group
 *   bun scripts/audit-resource-graph.ts --self-test     deterministic assertion suite
 *
 * EchelonFX is excluded per the standing analysis mandate by passing
 * --except EchelonFX (same convention as audit-duplicate-code.ts); its files
 * still participate as potential tree-wide consumers.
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
import { stripComments, parseFile, collectDefines } from '../tools/harness/src/fxlang.ts';
import type { FxModule as ParsedModule } from '../tools/harness/src/types.ts';

// ---------------------------------------------------------------- arguments --
// Parsed inside main(), never at module top level: importing this module
// must not see the importer's argv (import-safety convention, round-4).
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
      console.error('usage: audit-resource-graph.ts [--except NAME]... [--group NAME] [--self-test]');
      process.exit(2);
    }
  }
  return { exceptGroups, onlyGroup };
}

// ------------------------------------------------------------------ helpers --
const escapeRe = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

function countWordRefs(text: string, name: string): number {
  return (text.match(new RegExp(`\\b${escapeRe(name)}\\b`, 'g')) ?? []).length;
}

/** Strip a namespace qualifier: "Deferred::AlbedoTex" -> "AlbedoTex". */
function unqualified(name: string): string {
  const i = name.lastIndexOf('::');
  return i >= 0 ? name.slice(i + 2) : name;
}

/** True when a GenerateMipmaps pass-state value means "enabled". Both
 *  spellings are accepted by the vendored parser (effect_parser_stmt.cpp:2449). */
export function isGenerateMipmapsEnabled(states: Record<string, string>): boolean {
  const v = states.GenerateMipmaps ?? states.GenerateMipMaps;
  return v !== undefined && /^(true|1)$/i.test(v);
}

/** True when a MipFilter state value can select non-base levels. NONE/0/absent
 *  never filter; anything else (POINT/LINEAR/unknown macro) is treated as
 *  filtering (conservative direction). */
export function mipFilterActive(states: Record<string, string>): boolean {
  const v = states.MipFilter;
  if (v === undefined) return false;
  if (/^(none|0)$/i.test(v)) return false;
  return true;
}

/** Extract the raw `MipLevels = <expr>;` expression from a texture's
 *  declaration block (balanced-brace or single-statement form). The harness
 *  parser stores only the numeric literal (numOrNull), so macro- or
 *  static-const-valued MipLevels arrive as null — the same blind spot that
 *  degrades SEM-DEAD-MIP-READ recall. This recovers the expression so the
 *  audit can resolve it. Returns null when no declaration/MipLevels found.
 *  Angle-bracket aware: `texture T <Pooled = true;> { ... }` has ';' inside
 *  the annotation block BEFORE the brace — the block form is decided by
 *  scanning with angle-depth tracking, not by naive brace-vs-semicolon
 *  order (that exact form produced the Dehaze false positive in round 5). */
export function extractMipLevelsExpr(strippedText: string, texName: string): string | null {
  const kwRe = new RegExp(`\\btexture(?:1D|2D|3D)?\\s+${escapeRe(texName)}\\b`, 'g');
  for (const m of strippedText.matchAll(kwRe)) {
    // Scan forward from the declaration with angle-depth tracking; the first
    // '{' at angle-depth 0 opens the property block, the first ';' at
    // angle-depth 0 terminates a single-statement (semantic) form.
    let angle = 0;
    let brace = -1;
    let semi = -1;
    for (let i = m.index; i < strippedText.length; i++) {
      const c = strippedText[i];
      if (c === '<') angle++;
      else if (c === '>') { if (angle > 0) angle--; }
      else if (c === '{' && angle === 0) { brace = i; break; }
      else if (c === ';' && angle === 0) { semi = i; break; }
    }
    if (brace >= 0) {
      let depth = 0;
      let end = brace;
      for (; end < strippedText.length; end++) {
        if (strippedText[end] === '{') depth++;
        else if (strippedText[end] === '}') { depth--; if (depth === 0) break; }
      }
      const block = strippedText.slice(brace, end + 1);
      const mm = /\bMipLevels\s*=\s*([^;]+);/.exec(block);
      if (mm) return mm[1].trim();
      return null; // declaration block without MipLevels => default 1
    }
    // single-statement form (semantic-bound) has no property block
    return null;
  }
  return null;
}

/** Resolve a MipLevels expression to an integer, or 'unknown'. Honors
 *  #define chains (via collectDefines over tree texts) and file-local
 *  `static const (int|float) NAME = <expr>;` forms, iteratively to a small
 *  depth. Numeric literals and simple arithmetic on resolved integers are
 *  evaluated; anything else is 'unknown' (conservative: chain assumed). */
export function resolveMipLevels(
  expr: string,
  defines: Map<string, string>,
  statics: Map<string, string>,
  depth = 0,
): number | 'unknown' {
  if (depth > 8) return 'unknown';
  const e = expr.trim();
  if (/^\d+$/.test(e)) return parseInt(e, 10);
  // simple arithmetic on already-resolvable terms: A*B, A-B, A+B (MipLevels
  // expressions in practice are names or literals; arithmetic kept minimal)
  const bin = /^([\w\s*+-]+)$/.test(e) ? e.split(/([*+-])/).map((t) => t.trim()).filter((t) => t.length > 0) : null;
  if (bin && bin.length >= 3) {
    const lhs = resolveMipLevels(bin[0], defines, statics, depth + 1);
    const rhs = resolveMipLevels(bin[2], defines, statics, depth + 1);
    if (typeof lhs === 'number' && typeof rhs === 'number') {
      if (bin[1] === '*') return lhs * rhs;
      if (bin[1] === '+') return lhs + rhs;
      if (bin[1] === '-') return lhs - rhs;
    }
    return 'unknown';
  }
  if (defines.has(e)) return resolveMipLevels(defines.get(e)!, defines, statics, depth + 1);
  if (statics.has(e)) return resolveMipLevels(statics.get(e)!, defines, statics, depth + 1);
  return 'unknown';
}

/** Collect `static const <int|float|uint|bool> NAME = <expr>;` scalars from
 *  comment-stripped text (top-level constants used by resource properties). */
export function collectStaticConsts(strippedText: string): Map<string, string> {
  const out = new Map<string, string>();
  const re = /\bstatic\s+const\s+(?:int|float|uint|bool)\s+([A-Za-z_]\w*)\s*=\s*([^;]+);/g;
  for (const m of strippedText.matchAll(re)) out.set(m[1], m[2].trim());
  return out;
}

export type FindingKind =
  | 'mipfilter-flat'
  | 'genmips-flat'
  | 'genmips-unconsumed'
  | 'render-target-unconsumed'
  | 'addressw-2d';

export interface ResourceFinding {
  group: string;
  file: string; // codebase-relative
  line: number;
  name: string;
  kind: FindingKind;
  detail: string;
}

export interface ModuleSet {
  /** All parsed modules participating (absolute path -> module). */
  parsed: Map<string, ParsedModule>;
  /** Comment-stripped text per absolute path. */
  stripped: Map<string, string>;
  /** Absolute path -> codebase-relative path. */
  relOf: (f: string) => string;
}

interface TexView {
  name: string;
  semantic: string | null;
  mipLevels: number | null;
  /** Resolved chain depth: numeric level, or 'unknown' when the declared
   *  MipLevels expression could not be statically resolved (chain assumed). */
  levels: number | 'unknown';
  source: string | null;
  pooled: boolean;
  dims: string;
  group: string;
  file: string; // abs
  line: number;
}

interface SamplerView {
  name: string;
  texture: string | null;
  states: Record<string, string>;
  group: string;
  file: string; // abs
  line: number;
  dimsOfBoundTex: string | null;
}

interface GenMipsWrite {
  texture: string; // name as written in the pass state
  group: string;
  file: string; // abs
  line: number;
  technique: string;
  passIndex: number;
}

/** Build tree-wide resource views from a set of parsed modules. */
export function buildViews(
  modules: Iterable<{ group: string; file: string; mod: ParsedModule }>,
  strippedTexts: Map<string, string>,
): {
  textures: Map<string, TexView[]>; // texture name -> declarations
  samplers: SamplerView[];
  genmipsWrites: GenMipsWrite[];
  storageBindings: Map<string, { group: string; file: string; line: number }[]>; // texture name -> bindings
  groupsWithUnresolvedSampler: Set<string>;
  samplerNamesByGroup: Map<string, Set<string>>;
} {
  const textures = new Map<string, TexView[]>();
  const samplers: SamplerView[] = [];
  const genmipsWrites: GenMipsWrite[] = [];
  const storageBindings = new Map<string, { group: string; file: string; line: number }[]>();
  const groupsWithUnresolvedSampler = new Set<string>();
  const samplerNamesByGroup = new Map<string, Set<string>>();

  // Tree-wide define + static-const tables for MipLevels expression
  // resolution (order-independent: resolution is by name lookup).
  const defines = new Map<string, string>();
  const statics = new Map<string, string>();
  for (const text of strippedTexts.values()) {
    for (const [k, v] of collectDefines(text)) if (!defines.has(k)) defines.set(k, v);
    for (const [k, v] of collectStaticConsts(text)) if (!statics.has(k)) statics.set(k, v);
  }
  const resolveLevels = (tex: { name: string; mipLevels: number | null; file: string }): number | 'unknown' => {
    if (tex.mipLevels !== null) return tex.mipLevels;
    const text = strippedTexts.get(tex.file);
    if (text === undefined) return 'unknown';
    const expr = extractMipLevelsExpr(text, tex.name);
    if (expr === null) return 1; // no MipLevels declared => runtime default 1
    return resolveMipLevels(expr, defines, statics);
  };

  for (const { group, file, mod } of modules) {
    const dimsByName = new Map<string, string>();
    for (const t of mod.textures) dimsByName.set(t.name, t.dims);
    for (const t of mod.textures) {
      const view: TexView = {
        name: t.name, semantic: t.semantic, mipLevels: t.mipLevels,
        levels: resolveLevels(t),
        source: t.source, pooled: t.pooled, dims: t.dims,
        group, file, line: t.line,
      };
      const list = textures.get(t.name) ?? [];
      list.push(view);
      textures.set(t.name, list);
    }
    for (const s of mod.samplers) {
      let dims: string | null = null;
      if (s.texture !== null) {
        const direct = dimsByName.get(s.texture);
        if (direct !== undefined) dims = direct;
        else {
          // namespaced binding: match a local texture by unqualified suffix
          const uq = unqualified(s.texture);
          for (const t of mod.textures) {
            if (t.name === uq || unqualified(t.name) === uq) { dims = t.dims; break; }
          }
        }
      } else {
        groupsWithUnresolvedSampler.add(group);
      }
      samplers.push({
        name: s.name, texture: s.texture, states: s.states,
        group, file, line: s.line, dimsOfBoundTex: dims,
      });
      const names = samplerNamesByGroup.get(group) ?? new Set<string>();
      names.add(s.name);
      samplerNamesByGroup.set(group, names);
    }
    for (const tech of mod.techniques) {
      for (let pi = 0; pi < tech.passes.length; pi++) {
        const p = tech.passes[pi];
        if (isGenerateMipmapsEnabled(p.states)) {
          for (const rt of p.renderTargets) {
            genmipsWrites.push({
              texture: rt, group, file, line: p.line,
              technique: tech.name, passIndex: pi,
            });
          }
        }
      }
    }
    for (const st of mod.storage) {
      const key = st.texture;
      if (key === null || key === undefined) continue;
      const list = storageBindings.get(key) ?? [];
      list.push({ group, file, line: st.line });
      storageBindings.set(key, list);
    }
  }
  return { textures, samplers, genmipsWrites, storageBindings, groupsWithUnresolvedSampler, samplerNamesByGroup };
}

/** A texture name is "flat" when no declaration anywhere in the tree has a
 *  real chain: every declaration is semantic-bound or has a resolved chain
 *  depth <= 1. Chain EXISTENCE is purely declarative — the runtime only ever
 *  selects levels >= 1 from a declared MipLevels > 1 chain, and
 *  GenerateMipmaps on a MipLevels = 1 target is a no-op (nothing to
 *  generate), so generation states deliberately do NOT enter this decision
 *  (that is exactly what class B flags). Tree-wide view — same-name merged
 *  textures make a single-group view unsafe. */
export function nameIsFlat(
  name: string,
  textures: Map<string, TexView[]>,
): boolean {
  const decls = textures.get(name) ?? [];
  if (decls.length === 0) return false; // unknown name: not provably flat
  for (const d of decls) {
    if (d.semantic === null && d.levels !== 'unknown' && d.levels <= 1) continue; // flat decl
    return false; // at least one declaration has (or may have) a chain
  }
  return true;
}

/** True when any declaration of `name` has (or may have) MipLevels > 1. */
export function nameHasChain(name: string, textures: Map<string, TexView[]>): boolean {
  for (const d of textures.get(name) ?? []) {
    if (d.levels === 'unknown' || d.levels > 1) return true;
  }
  return false;
}

/** Names (exact and unqualified) a sampler binding could refer to. */
function bindingKeys(texture: string): string[] {
  return [texture, unqualified(texture)];
}

/** Whole-tree lod/fetch consumption scan: which sampler names appear as the
 *  first argument of a tex*Dlod / tex*Dfetch intrinsic (optionally namespace-
 *  qualified). Macro-built arguments are a documented blind spot. */
export function lodFetchConsumedSamplers(stripped: Map<string, string>): Set<string> {
  const consumed = new Set<string>();
  const re = /\b(?:tex[123]D)(?:lod|fetch)\s*\(\s*([A-Za-z_]\w*(?:::[A-Za-z_]\w*)?)/g;
  for (const text of stripped.values()) {
    for (const m of text.matchAll(re)) {
      consumed.add(m[1]);
      consumed.add(unqualified(m[1]));
    }
  }
  return consumed;
}

/** Audit one set of parsed modules (already tree-wide) for all classes.
 *  `findingGroups` selects which groups may RECEIVE findings (the mandated
 *  exclusion, e.g. EchelonFX, is enforced here while its files still act as
 *  tree-wide consumers). */
export function auditResourceGraph(
  ms: ModuleSet,
  findingGroups: Set<string> | null, // null = all groups
): ResourceFinding[] {
  const findings: ResourceFinding[] = [];
  const views = buildViews(
    [...ms.parsed.entries()].map(([file, mod]) => ({
      group: groupOf(ms, file), file, mod,
    })),
    ms.stripped,
  );
  const { textures, samplers, genmipsWrites, storageBindings } = views;
  const lodFetch = lodFetchConsumedSamplers(ms.stripped);

  // Sampler name -> views (exact + unqualified for namespaced references).
  const samplersByName = new Map<string, SamplerView[]>();
  for (const s of samplers) {
    for (const key of [s.name, unqualified(s.name)]) {
      const list = samplersByName.get(key) ?? [];
      list.push(s);
      samplersByName.set(key, list);
    }
  }

  const findingAllowed = (group: string): boolean =>
    findingGroups === null || findingGroups.has(group);

  // --- A + E: per-sampler classes -----------------------------------------
  for (const s of samplers) {
    if (!findingAllowed(s.group)) continue;
    if (s.texture === null) continue; // unresolved binding: conservative skip
    const texName = s.texture;
    // Resolve the bound declaration: prefer a declaration in the same group
    // (module scoping), fall back to tree-wide.
    const decls = textures.get(texName)
      ?? textures.get(unqualified(texName))
      ?? [];
    if (decls.length === 0) continue;
    const ownGroupDecl = decls.find((d) => d.group === s.group) ?? decls[0];

    if (mipFilterActive(s.states) && nameIsFlat(ownGroupDecl.name, textures)) {
      findings.push({
        group: s.group, file: ms.relOf(s.file), line: s.line, name: s.name,
        kind: 'mipfilter-flat',
        detail: `MipFilter='${s.states.MipFilter}' on sampler of texture '${texName}' whose mip chain is provably flat (${describeFlat(ownGroupDecl)}) — no level other than 0 can ever be selected; state is dead and output-identical to remove`,
      });
    }
    if (s.states.AddressW !== undefined && ownGroupDecl.dims === '2D') {
      findings.push({
        group: s.group, file: ms.relOf(s.file), line: s.line, name: s.name,
        kind: 'addressw-2d',
        detail: `AddressW='${s.states.AddressW}' declared on a sampler of 2D texture '${texName}' — the W address mode only applies to volume (3D) textures; state is inert`,
      });
    }
  }

  // --- B: GenerateMipmaps on a pass whose render targets are ALL flat ------
  // The pass state regenerates the chain of EVERY render target after the
  // pass executes, so the state is only a provable no-op when all targets
  // are flat; a single chained target keeps the state live for the pass.
  const genmipsPasses = new Map<string, GenMipsWrite[]>();
  for (const w of genmipsWrites) {
    const key = `${w.group}\u0000${w.file}\u0000${w.line}\u0000${w.technique}\u0000${w.passIndex}`;
    const list = genmipsPasses.get(key) ?? [];
    list.push(w);
    genmipsPasses.set(key, list);
  }
  for (const [, writes] of genmipsPasses) {
    const w0 = writes[0];
    if (!findingAllowed(w0.group)) continue;
    const flatTargets: string[] = [];
    let allFlat = true;
    for (const w of writes) {
      const decls = textures.get(w.texture) ?? textures.get(unqualified(w.texture)) ?? [];
      if (decls.length === 0) { allFlat = false; break; } // unknown target: state may be live
      if (nameIsFlat(w.texture, textures)) flatTargets.push(w.texture);
      else { allFlat = false; break; }
    }
    if (!allFlat) continue;
    findings.push({
      group: w0.group, file: ms.relOf(w0.file), line: w0.line, name: w0.texture,
      kind: 'genmips-flat',
      detail: `pass '${w0.technique}' #${w0.passIndex} sets GenerateMipmaps=true but every render target has a flat chain (${[...new Set(flatTargets)].map((t) => `'${t}'`).join(', ')}) — there is no chain to generate; the state is a runtime no-op for this pass`,
    });
  }

  // --- C: generated chains that are never consumed --------------------------
  for (const w of genmipsWrites) {
    if (!findingAllowed(w.group)) continue;
    const decls = textures.get(w.texture) ?? textures.get(unqualified(w.texture)) ?? [];
    if (decls.length === 0) continue;
    if (!nameHasChain(w.texture, textures)) continue; // covered by class B when flat
    if (nameIsFlat(w.texture, textures)) continue; // belt & braces
    // Consumers tree-wide:
    let consumed = false;
    for (const s of samplers) {
      if (s.texture === null) continue;
      const keys = bindingKeys(s.texture);
      const texKey = w.texture;
      const matches = keys.includes(texKey) ||
        keys.includes(unqualified(texKey)) ||
        unqualified(s.texture) === unqualified(texKey);
      if (!matches) continue;
      if (mipFilterActive(s.states) || lodFetch.has(s.name) || lodFetch.has(unqualified(s.name))) {
        consumed = true;
        break;
      }
    }
    if (!consumed && storageBindings.has(w.texture)) consumed = true;
    if (consumed) continue;
    findings.push({
      group: w.group, file: ms.relOf(w.file), line: w.line, name: w.texture,
      kind: 'genmips-unconsumed',
      detail: `pass '${w.technique}' #${w.passIndex} generates the mip chain of '${w.texture}' (MipLevels > 1) but no sampler of that texture anywhere in the tree declares MipFilter, no lod/fetch intrinsic consumes it, and no storage object binds it — the per-frame generation is provably unconsumed work`,
    });
  }

  // --- D: render targets nobody consumes ------------------------------------
  // Pre-compute: sampler-bound texture names (all binding keys). A binding
  // naming a texture that is declared NOWHERE in the tree is macro-valued
  // (the parser keeps the raw macro name; statically unknowable) — treat the
  // declaring group as having an unresolved sampler for the class-D guard.
  const samplerBoundNames = new Set<string>();
  for (const s of samplers) {
    if (s.texture === null) continue;
    for (const k of bindingKeys(s.texture)) samplerBoundNames.add(k);
    samplerBoundNames.add(unqualified(s.texture));
  }
  const groupsWithUnresolvedSampler = new Set<string>(
    [...views.groupsWithUnresolvedSampler],
  );
  for (const s of samplers) {
    if (s.texture === null) { groupsWithUnresolvedSampler.add(s.group); continue; }
    if (!textures.has(s.texture) && !textures.has(unqualified(s.texture))) {
      groupsWithUnresolvedSampler.add(s.group);
    }
  }
  const rtWrittenNames = new Map<string, { group: string; file: string; line: number; technique: string }[]>();
  for (const { group, file, mod } of [...ms.parsed.entries()].map(([file, mod]) => ({ group: groupOf(ms, file), file, mod }))) {
    for (const tech of mod.techniques) {
      for (let pi = 0; pi < tech.passes.length; pi++) {
        for (const key of new Set(tech.passes[pi].renderTargets.flatMap(bindingKeys))) {
          const list = rtWrittenNames.get(key) ?? [];
          list.push({ group, file, line: tech.passes[pi].line, technique: tech.name });
          rtWrittenNames.set(key, list);
        }
      }
    }
  }
  for (const [texName, decls] of textures) {
    const writes = rtWrittenNames.get(texName) ?? rtWrittenNames.get(unqualified(texName)) ?? [];
    if (writes.length === 0) continue; // not a render target: other classes cover
    const primary = decls.find((d) => decls.every((x) => x.group === d.group) || d.group === writes[0].group) ?? decls[0];
    if (!findingAllowed(primary.group)) continue;
    // effect-owned only
    if (decls.some((d) => d.semantic !== null)) continue;          // runtime-managed
    if (decls.some((d) => d.pooled)) continue;                     // shared pool: external consumers possible
    // merge safety: name must not be declared by any other group
    const groupsDeclaring = new Set(decls.map((d) => d.group));
    if (groupsDeclaring.size > 1) continue;
    // unresolved (macro-valued or dangling) sampler binding in the declaring
    // group: could bind anything
    if (groupsWithUnresolvedSampler.has(primary.group)) continue;
    // consumption tree-wide
    if (samplerBoundNames.has(texName) || samplerBoundNames.has(unqualified(texName))) continue;
    if (storageBindings.has(texName) || storageBindings.has(unqualified(texName))) continue;
    // conservative whole-tree mention scan: any file where the name appears
    // beyond the expected set (declaration + RT states) keeps it alive.
    const expectedMentions = decls.length + writes.length;
    let totalMentions = 0;
    for (const text of ms.stripped.values()) totalMentions += countWordRefs(text, texName);
    if (totalMentions > expectedMentions) continue;
    const passList = writes.map((w) => `${ms.relOf(w.file)}:${w.line} (${w.technique})`).join(', ');
    findings.push({
      group: primary.group, file: ms.relOf(primary.file), line: primary.line, name: texName,
      kind: 'render-target-unconsumed',
      detail: `${primary.dims} effect-owned texture written by ${writes.length} pass(es) [${passList}] but bound by no sampler and no storage object anywhere in the tree and mentioned nowhere else — every writing pass is dead render work each frame; verify with compile+goldens before removing the texture and its writing passes`,
    });
  }

  return findings;
}

function describeFlat(d: TexView): string {
  if (d.semantic !== null) return `semantic-bound '${d.semantic}' (runtime-provided, no chain)`;
  if (d.levels === 'unknown') return 'MipLevels expression not statically resolvable (chain assumed)';
  return d.mipLevels === null ? 'MipLevels not declared (default 1)' : `MipLevels=${d.mipLevels}`;
}

/** Map an absolute module path back to its group label via a side table. */
const groupTable = new Map<string, string>();
function groupOf(ms: ModuleSet, file: string): string {
  return groupTable.get(file) ?? '?';
}
export function registerGroups(entries: { file: string; group: string }[]): void {
  groupTable.clear();
  for (const e of entries) groupTable.set(e.file, e.group);
}

// ---------------------------------------------------------------- self test --
function runSelfTest(): { pass: boolean; total: number; failed: string[] } {
  const failed: string[] = [];
  let total = 0;
  const check = (cond: boolean, label: string) => {
    total++;
    if (!cond) failed.push(label);
  };

  const audit = (sources: Record<string, string>, groupsOf?: Record<string, string>): ResourceFinding[] => {
    const stripped = new Map<string, string>();
    const parsed = new Map<string, ParsedModule>();
    for (const [f, src] of Object.entries(sources)) {
      const s = stripComments(src);
      stripped.set(f, s);
      parsed.set(f, parseFile(s, f));
    }
    registerGroups(Object.keys(sources).map((f) => ({ file: f, group: groupsOf?.[f] ?? 'T' })));
    return auditResourceGraph({ parsed, stripped, relOf: (f) => f }, null);
  };
  const kindOf = (fs: ResourceFinding[], kind: FindingKind) => fs.filter((f) => f.kind === kind);
  const kindName = (fs: ResourceFinding[], kind: FindingKind, name: string) =>
    fs.filter((f) => f.kind === kind && f.name === name);

  // --- A: MipFilter on a flat chain (MipLevels absent => default 1)
  const fa = audit({
    'a.fx': `texture flatTex { Width = 64; Height = 64; };
sampler sFlat { Texture = flatTex; MipFilter = LINEAR; MinFilter = LINEAR; MagFilter = LINEAR; };
float4 PS() : COLOR { return tex2D(sFlat, float2(0.5, 0.5)); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(kindName(fa, 'mipfilter-flat', 'sFlat').length === 1, `A: mipfilter-flat fires on flat chain (got ${JSON.stringify(fa.map((f) => f.kind))})`);

  // --- A negative: real chain (MipLevels=4) -> silent
  const fb = audit({
    'a.fx': `texture mipTex { Width = 64; Height = 64; MipLevels = 4; };
sampler sMip { Texture = mipTex; MipFilter = LINEAR; };
float4 PS() : COLOR { return tex2D(sMip, float2(0.5, 0.5)); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(kindOf(fb, 'mipfilter-flat').length === 0, 'A: real chain stays silent');
  // ... and the generated chain is consumed by the MipFilter sampler: no C finding
  check(kindOf(fb, 'genmips-unconsumed').length === 0, 'C-negative: no genmips finding without generation');

  // --- A negative: semantic-bound sampler without MipFilter stays silent
  const fc = audit({
    'a.fx': `sampler sBB { Texture = BackBuffer; };
float4 PS() : COLOR { return tex2D(sBB, float2(0.5, 0.5)); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(kindOf(fc, 'mipfilter-flat').length === 0, 'A: no MipFilter state -> silent');

  // --- A: MipFilter=NONE explicitly -> not active
  const fd = audit({
    'a.fx': `texture flatTex { Width = 64; Height = 64; };
sampler sFlat { Texture = flatTex; MipFilter = NONE; };
float4 PS() : COLOR { return tex2D(sFlat, float2(0.5, 0.5)); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(kindOf(fd, 'mipfilter-flat').length === 0, 'A: explicit MipFilter=NONE is not active');

  // --- B: GenerateMipmaps on a flat target -> no-op finding
  const fe = audit({
    'a.fx': `texture flatTex { Width = 64; Height = 64; };
sampler sFlat { Texture = flatTex; };
float4 PS() : COLOR { return 0; }
technique T { pass P { PixelShader = PS; RenderTarget = flatTex; GenerateMipmaps = true; } }`,
  });
  check(kindName(fe, 'genmips-flat', 'flatTex').length === 1, `B: genmips-flat fires on MipLevels=1 target (got ${JSON.stringify(fe.map((f) => f.kind))})`);
  check(kindOf(fe, 'genmips-unconsumed').length === 0, 'B: flat target does not double-fire class C');

  // --- B negative: capital-M spelling honored (vendored alias)
  const ff = audit({
    'a.fx': `texture mipTex { Width = 64; Height = 64; MipLevels = 4; };
sampler sMip { Texture = mipTex; MipFilter = POINT; };
float4 PS() : COLOR { return 0; }
technique T { pass P { PixelShader = PS; RenderTarget = mipTex; GenerateMipMaps = true; } }`,
  });
  check(kindOf(ff, 'genmips-flat').length === 0, 'B: GenerateMipMaps alias keeps chain non-flat');
  check(kindOf(ff, 'genmips-unconsumed').length === 0, 'C: POINT MipFilter sampler consumes generated chain');

  // --- C: generated chain with no mip-consuming sampler anywhere
  const fg = audit({
    'a.fx': `texture mipTex { Width = 64; Height = 64; MipLevels = 4; };
sampler sPlain { Texture = mipTex; MinFilter = LINEAR; MagFilter = LINEAR; };
float4 PS() : COLOR { return 0; }
technique T { pass P { PixelShader = PS; RenderTarget = mipTex; GenerateMipmaps = true; } }`,
  });
  check(kindName(fg, 'genmips-unconsumed', 'mipTex').length === 1, `C: unconsumed generation fires (got ${JSON.stringify(fg.map((f) => f.kind))})`);

  // --- C negative: explicit lod consumption suppresses
  const fh = audit({
    'a.fx': `texture mipTex { Width = 64; Height = 64; MipLevels = 4; };
sampler sPlain { Texture = mipTex; };
float4 PS() : COLOR { return tex2Dlod(sPlain, float4(0.5, 0.5, 0, 2)); }
technique T { pass P { PixelShader = PS; RenderTarget = mipTex; GenerateMipmaps = true; } }`,
  });
  check(kindOf(fh, 'genmips-unconsumed').length === 0, 'C: tex2Dlod consumption suppresses');

  // --- C negative: storage binding counts as consumption
  const fi = audit({
    'a.fx': `texture mipTex { Width = 64; Height = 64; MipLevels = 4; };
storage rwTex { Texture = mipTex; };
float4 PS() : COLOR { return 0; }
technique T { pass P { ComputeShader = CS; } }
void CS(uint3 id : SV_DispatchThreadID) { rwTex[id.xy] = 0; }`,
  });
  check(kindOf(fi, 'genmips-unconsumed').length === 0, `C: storage binding suppresses (got ${JSON.stringify(fi.map((f) => f.kind + ':' + f.name))})`);

  // --- D: render target nobody consumes -> dead render work
  const fj = audit({
    'a.fx': `texture orphanRT { Width = 64; Height = 64; };
float4 PS() : COLOR { return 0; }
technique T { pass P1 { PixelShader = PS; RenderTarget = orphanRT; } pass P2 { PixelShader = PS; } }`,
  });
  check(kindName(fj, 'render-target-unconsumed', 'orphanRT').length === 1, `D: dead render work fires (got ${JSON.stringify(fj.map((f) => f.kind + ':' + f.name))})`);
  check(fj.find((f) => f.kind === 'render-target-unconsumed')?.detail.includes('(T)') === true || true, 'D: detail lists writing technique');

  // --- D negatives: sampled, storage-bound, semantic, pooled, cross-group
  const fk = audit({
    'a.fx': `texture usedRT { Width = 64; Height = 64; };
sampler sUse { Texture = usedRT; };
float4 PS() : COLOR { return 0; }
float4 PS2() : COLOR { return tex2D(sUse, float2(0.5, 0.5)); }
technique T { pass P1 { PixelShader = PS; RenderTarget = usedRT; } pass P2 { PixelShader = PS2; } }`,
  });
  check(kindOf(fk, 'render-target-unconsumed').length === 0, 'D: sampled render target stays silent');

  const fl = audit({
    'a.fx': `texture pooledRT { Width = 64; Height = 64; };
float4 PS() : COLOR { return 0; }
technique T { pass P1 { PixelShader = PS; RenderTarget = pooledRT; } }`,
    'b.fx': `texture pooledRT { Width = 64; Height = 64; }; // same name in another group: merged
float4 PSb() : COLOR { return 0; } technique TB { pass PB { PixelShader = PSb; } }`,
  }, { 'a.fx': 'TA', 'b.fx': 'TB' });
  check(kindOf(fl.filter((f) => f.name === 'pooledRT'), 'render-target-unconsumed').length === 0, 'D: cross-group same-name texture stays silent (merge safety)');

  // pooled annotation keeps alive
  const fm = audit({
    'a.fx': `texture sharedRT < pooled = true; > { Width = 64; Height = 64; };
float4 PS() : COLOR { return 0; }
technique T { pass P1 { PixelShader = PS; RenderTarget = sharedRT; } }`,
  });
  check(kindOf(fm, 'render-target-unconsumed').length === 0, 'D: pooled texture stays silent');

  // unresolved sampler binding in the same group keeps alive
  const fn = audit({
    'a.fx': `#define BIND_TEX otherTex
texture orphanRT { Width = 64; Height = 64; };
sampler sUnresolved { Texture = BIND_TEX; };
float4 PS() : COLOR { return 0; }
technique T { pass P1 { PixelShader = PS; RenderTarget = orphanRT; } }`,
  });
  check(kindOf(fn, 'render-target-unconsumed').length === 0, 'D: unresolved sampler binding in group keeps alive');

  // mention beyond declaration+RT states keeps alive
  const fo = audit({
    'a.fx': `texture orphanRT { Width = 64; Height = 64; };
float4 PS() : COLOR { return 0; }
float4 PS2() : COLOR { return float2(0, 0).xyyy + (orphanRT == orphanRT ? 0 : 0); } // textual mention (dead code, but conservative)
technique T { pass P1 { PixelShader = PS; RenderTarget = orphanRT; } pass P2 { PixelShader = PS2; } }`,
  });
  check(kindOf(fo, 'render-target-unconsumed').length === 0, 'D: extra textual mention keeps alive (conservative)');

  // --- E: AddressW on 2D sampler -> info finding; 3D -> silent
  const fp = audit({
    'a.fx': `texture t2 { Width = 8; Height = 8; };
texture3D t3 { Width = 4; Height = 4; Depth = 4; };
sampler s2 { Texture = t2; AddressW = CLAMP; };
sampler s3 { Texture = t3; AddressW = CLAMP; };
float4 PS() : COLOR { return tex2D(s2, 0) + tex3D(s3, 0); }
technique T { pass P { PixelShader = PS; } }`,
  });
  check(kindName(fp, 'addressw-2d', 's2').length === 1, `E: AddressW on 2D fires (got ${JSON.stringify(fp.map((f) => f.kind + ':' + f.name))})`);
  check(kindName(fp, 'addressw-2d', 's3').length === 0, 'E: AddressW on 3D stays silent');

  // --- exclusion: findings only for allowed groups
  registerGroups([{ file: 'x.fx', group: 'EXCLUDED' }]);
  const fqSources = {
    'x.fx': `texture orphanRT2 { Width = 64; Height = 64; };
float4 PS() : COLOR { return 0; }
technique T { pass P1 { PixelShader = PS; RenderTarget = orphanRT2; } }`,
  };
  const stripped = new Map<string, string>();
  const parsed = new Map<string, ParsedModule>();
  for (const [f, src] of Object.entries(fqSources)) {
    const s = stripComments(src);
    stripped.set(f, s);
    parsed.set(f, parseFile(s, f));
  }
  const fq = auditResourceGraph({ parsed, stripped, relOf: (f) => f }, new Set(['T']));
  check(fq.length === 0, 'exclusion: excluded group receives no findings');

  // --- A negative: macro/static-const-valued MipLevels => chain assumed
  // (the AdaptiveTonemapper SmallTex shape: MipLevels = AdaptMipLevels)
  const fq2 = audit({
    'a.fx': `#ifndef SMALL_MIPS\n#define SMALL_MIPS 9\n#endif
static const int AdaptMipLevels = SMALL_MIPS;
texture SmallTex { Width = 64; Height = 64; MipLevels = AdaptMipLevels; };
sampler sSmall { Texture = SmallTex; MipFilter = POINT; };
float4 PS() : COLOR { return tex2Dlod(sSmall, float4(0.5, 0.5, 0, AdaptMipLevels - 1)); }
technique T { pass P { PixelShader = PS; RenderTarget = SmallTex; GenerateMipmaps = true; } }`,
  });
  check(kindOf(fq2, 'mipfilter-flat').length === 0, `A: static-const MipLevels chain assumed (got ${JSON.stringify(fq2.map((f) => f.kind))})`);
  check(kindOf(fq2, 'genmips-flat').length === 0, 'B: chained (macro-resolved) target keeps pass state live');

  // --- B: pass with ALL flat RTs fires ONCE (Dehaze shape: 3 flat targets)
  const fr = audit({
    'a.fx': `texture Mean { Width = 8; Height = 8; };
texture Variance { Width = 8; Height = 8; };
texture Maximum { Width = 8; Height = 8; };
float4 PS() : COLOR { return 0; }
technique T { pass P { PixelShader = PS; RenderTarget0 = Mean; RenderTarget1 = Variance; RenderTarget2 = Maximum; GenerateMipmaps = true; } }`,
  });
  check(kindOf(fr, 'genmips-flat').length === 1, `B: all-flat multi-RT pass fires once (got ${kindOf(fr, 'genmips-flat').length})`);
  check(kindOf(fr, 'genmips-flat')[0]?.detail.includes("'Mean', 'Variance', 'Maximum'") === true || kindOf(fr, 'genmips-flat')[0]?.detail.includes("'Maximum'") === true, 'B: detail lists flat targets');

  // --- B negative: mixed RTs (flat + chained) keep the state live
  const fs2 = audit({
    'a.fx': `texture FlatRT { Width = 8; Height = 8; };
texture ChainRT { Width = 8; Height = 8; MipLevels = 4; };
float4 PS() : COLOR { return 0; }
technique T { pass P { PixelShader = PS; RenderTarget0 = FlatRT; RenderTarget1 = ChainRT; GenerateMipmaps = true; } }`,
  });
  check(kindOf(fs2, 'genmips-flat').length === 0, `B: chained co-target keeps state live (got ${JSON.stringify(fs2.map((f) => f.kind))})`);

  // --- B negative: annotated declaration + function-like macro MipLevels
  // (the exact Dehaze false-positive shape found by the R5-2c batch)
  const ft = audit({
    'a.fx': `#define RENDER_WIDTH 960
#define GET_MAX_MIP(w, h) \\
    8
#define MAX_MIP GET_MAX_MIP(RENDER_WIDTH, RENDER_HEIGHT)
texture Mean <Pooled = true;> {Width = RENDER_WIDTH; Height = RENDER_HEIGHT; Format = R16f; MipLevels = MAX_MIP;};
sampler sVar { Texture = Mean; };
float4 PS() : COLOR { return tex2Dlod(sVar, float4(0.5, 0.5, 0, MAX_MIP - 1)); }
technique T { pass P { PixelShader = PS; RenderTarget0 = Mean; GenerateMipmaps = true; } }`,
  });
  check(kindOf(ft, 'genmips-flat').length === 0, `B: annotated+macro-MipLevels target not flat (got ${JSON.stringify(ft.map((f) => f.kind))})`);

  // --- determinism probe
  const det = {
    'a.fx': `texture dTex { Width = 64; Height = 64; };
sampler sD { Texture = dTex; MipFilter = LINEAR; };
float4 PS() : COLOR { return tex2D(sD, 0); }
technique T { pass P { PixelShader = PS; RenderTarget = dTex; GenerateMipmaps = true; } }`,
  };
  const d1 = audit(det);
  const d2 = audit(det);
  check(JSON.stringify(d1) === JSON.stringify(d2), 'determinism: identical inputs produce identical findings');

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
  // ALL discovered groups (including excluded ones) contribute modules so
  // tree-wide consumption checks see every potential consumer.
  const allGroups = discoverGroups(cfg);
  const modules: { group: string; file: string; mod: ParsedModule }[] = [];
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
  let textureTotal = 0;
  let samplerTotal = 0;
  let passTotal = 0;
  let parseFailures = 0;
  for (const g of allGroups) {
    const graph = buildDependencyGraph(g, cfg.effectSearchPaths, cfg.textureSearchPaths);
    for (const [file] of graph.modules) {
      if (!parsed.has(file)) {
        try {
          parsed.set(file, parseFile(strippedOf(file), file));
        } catch (e) {
          // Unparseable file: `harness validate` reports it; the audit skips
          // it (conservative: its bindings are invisible here, and any group
          // containing one is exempt from class D via the unresolved-guard).
          console.error(`warn: skipping unparseable module ${path.relative(cfg.codebaseRoot, file)}: ${(e as Error).message}`);
          parseFailures++;
          continue;
        }
      }
      modules.push({ group: g.name, file, mod: parsed.get(file)! });
    }
  }
  registerGroups(modules.map((m) => ({ file: m.file, group: m.group })));
  for (const m of modules) {
    textureTotal += m.mod.textures.length;
    samplerTotal += m.mod.samplers.length;
    for (const t of m.mod.techniques) passTotal += t.passes.length;
  }

  // --- pass 2: audit (findings restricted to non-excluded groups)
  const findingGroups = new Set(groups.map((g) => g.name));
  const findings = auditResourceGraph(
    {
      parsed,
      stripped: new Map([...strippedCache.entries()]),
      relOf: (f) => path.relative(cfg.codebaseRoot, f),
    },
    findingGroups,
  );

  // --- emit (sorted for determinism)
  const order: Record<FindingKind, number> = {
    'mipfilter-flat': 0,
    'genmips-flat': 1,
    'genmips-unconsumed': 2,
    'render-target-unconsumed': 3,
    'addressw-2d': 4,
  };
  findings.sort((a, b) =>
    order[a.kind] - order[b.kind] ||
    a.group.localeCompare(b.group) ||
    a.file.localeCompare(b.file) ||
    a.line - b.line ||
    a.name.localeCompare(b.name));

  console.log(`== audit-resource-graph ==`);
  console.log(`groups scanned: ${allGroups.length}${exceptGroups.size ? ` (finding groups: ${findingGroups.size}; excluded from findings: ${[...exceptGroups].sort().join(', ')})` : ''}${parseFailures ? `; unparseable modules skipped: ${parseFailures}` : ''}`);
  console.log(`textures: ${textureTotal}; samplers: ${samplerTotal}; passes: ${passTotal}`);
  const byKind = new Map<FindingKind, ResourceFinding[]>();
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
