/**
 * audit-shader-dead-functions.ts — tree-wide shader-level dead-function audit
 * (round 7; mandate requirements 2, 4, 8, 10 support).
 *
 * Preceding rounds audited uniforms (audit-ui-annotations.ts), TypeScript
 * exports (audit-dead-exports.ts), textures/passes/samplers (static analysis),
 * and includes (audit-include-hygiene.ts) — but *shader function definitions*
 * were never systematically audited (proof of the gap: CShade cMath.fxh
 * CMath_GetNAN was defined and referenced by nothing, yet every prior audit
 * reported clean). This tool closes that gap.
 *
 * Reuses the harness's own FX parser (fxlang.ts parseModule) and group
 * discovery (sandbox.ts discoverGroups) so function spans are exactly as
 * authoritative as the harness static analyzers — no re-implementation.
 *
 * Semantics (conservative by construction — never fabricates a finding):
 *   A function is DEAD iff, after stripping comments, every identifier
 *   occurrence of its name outside its own definition span (declaration line
 *   through balanced body close) lies inside the definition span of another
 *   function that is itself dead (fixpoint — transitively unreachable from
 *   any live reference). References counted across the group's ENTIRE
 *   liveness pool, so any of the following keeps a function alive:
 *     - technique pass entry points (VS/PS/CS assignment text)
 *     - global/static initializer calls, uniform-annotation expressions
 *     - function-like macro BODIES anywhere in the pool (a macro that is
 *       never invoked still counts — token-level attribution is impossible
 *       without expanding the preprocessor; documented blind spot, same as
 *       audit-ui-annotations)
 *     - string literals (conservatively treated as uses)
 *     - header-harness fixtures for the group (test-only liveness is
 *       reported separately as the info class 'fixture-only', never as dead)
 *     - the _root pseudo-group (ReShade.fxh, Blending.fxh, Macros.fxh,
 *       DrawText.fxh, ...): pool is the WHOLE production tree because any
 *       group may include root headers
 *     - cross-group includes: any `#include "../..."` escaping the group
 *       directory pulls the included file's text into the pool (so the
 *       EchelonFX-internal subdirectory pattern remains sound; round-13:
 *       EchelonFX itself is IN the default pool — the earlier mandate
 *       exclusion was lifted when the group entered analysis scope).
 *
 * Output classes (deterministic, sorted):
 *   dead             — zero live references (removal candidates; triage before
 *                      any action: check preprocessor conditionals and macros)
 *   fixture-only     — alive, but every reference lives in header-harness
 *                      fixtures (test-only liveness; info, not dead)
 *   contract-required — zero live references, but a contiguous `//` comment
 *                      block directly above the declaration carries the
 *                      `contract-required:` marker: the function is pinned
 *                      Core API surface (e.g. the EchelonFX depth-region gate
 *                      that echelonfx_validate.py requires verbatim). Info,
 *                      not a removal candidate — the contract gate outranks
 *                      liveness for framework API.
 *
 * Usage:
 *   bun scripts/audit-shader-dead-functions.ts                tree audit
 *   bun scripts/audit-shader-dead-functions.ts --except NAME  exclude a group (repeatable)
 *   bun scripts/audit-shader-dead-functions.ts --group NAME   restrict to one group
 *   bun scripts/audit-shader-dead-functions.ts --self-test    deterministic assertion suite
 *
 * Determinism: all output lists are sorted; no timestamps, no wall-clock.
 * Exit codes: 0 = run completed (findings are informational), 1 = internal
 *             error or self-test failure, 2 = usage error.
 * Read-only: writes nothing except stdout.
 */
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import { loadConfigs } from '../tools/harness/src/config.ts';
import { discoverGroups } from '../tools/harness/src/sandbox.ts';
import { readFileText } from '../tools/harness/src/util.ts';
import { stripComments, parseModule } from '../tools/harness/src/fxlang.ts';
import type { FxFunction } from '../tools/harness/src/types.ts';

// ---------------------------------------------------------------- arguments --
// Parsed inside the driver, never at module top level: importing this module
// must not see the importer's argv (import-safety convention, round-4/5/6).
function parseArgs(): { exceptGroups: Set<string>; onlyGroup: string | null; selfTest: boolean } {
  const args = process.argv.slice(2);
  const exceptGroups = new Set<string>();
  let onlyGroup: string | null = null;
  let selfTest = false;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--except') exceptGroups.add(args[++i]);
    else if (args[i] === '--group') onlyGroup = args[++i];
    else if (args[i] === '--self-test') selfTest = true;
    else {
      console.error(`error: unknown argument '${args[i]}'`);
      console.error('usage: audit-shader-dead-functions.ts [--except NAME]... [--group NAME] [--self-test]');
      process.exit(2);
    }
  }
  return { exceptGroups, onlyGroup, selfTest };
}

// ------------------------------------------------------------------- types --
export interface FnFinding {
  group: string;
  file: string; // path relative to the shaders root
  line: number;
  name: string;
}

export interface AuditResult {
  groupsScanned: string[];
  defFileCount: number;
  functionCount: number;
  dead: FnFinding[];
  fixtureOnly: FnFinding[];
  contractRequired: FnFinding[];
  suppressed: string[];
  notes: string[];
}

interface FnDef {
  group: string;
  file: string; // absolute
  rel: string; // relative to shaders root
  name: string;
  line: number;
  declStart: number; // offset of the declaration line start in the stripped text
  bodyEnd: number; // offset of the balanced body close in the stripped text
  unreliable?: string; // set when the span is suspect (parser derailment) — excluded from candidacy
}

// ------------------------------------------------------------------ helpers --
const CONTRACT_MARKER = 'contract-required:';

/**
 * True when a contiguous `//` comment block directly above the declaration
 * line carries the `contract-required:` marker. Contiguity (the scan stops at
 * the first non-`//` line) keeps the rule deterministic — no fuzzy attribution.
 * Operates on the RAW file text: the parser strips comments, so the marker is
 * invisible to span text.
 */
function precedingCommentHasMarker(rawLines: string[], declLine1: number): boolean {
  const idx = declLine1 - 1;
  if (idx <= 0 || idx >= rawLines.length) return false;
  let found = false;
  for (let i = idx - 1; i >= 0; i--) {
    const t = rawLines[i].trim();
    if (!t.startsWith('//')) break;
    if (t.includes(CONTRACT_MARKER)) found = true;
  }
  return found;
}

function lineStartsOf(text: string): number[] {
  const starts = [0];
  for (let i = 0; i < text.length; i++) if (text[i] === '\n') starts.push(i + 1);
  return starts;
}

function lineStartFor(starts: number[], line1: number): number {
  const idx = Math.min(Math.max(0, line1 - 1), starts.length - 1);
  return starts[idx];
}

function walkShaderFiles(dir: string, out: string[] = []): string[] {
  if (!fs.existsSync(dir)) return out;
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) walkShaderFiles(p, out);
    else if (e.isFile() && /\.(fx|fxh|h)$/i.test(e.name)) out.push(p);
  }
  return out;
}

/** `#include "rel"` targets that escape the given base directory. Returns
 *  absolute paths that exist under the shaders root (cross-group or
 *  root-header pulls). Macro-generated includes (`#include MACRO`) are
 *  conservatively ignored (caller pools already over-approximate). */
function externalIncludes(strippedText: string, baseDir: string, shadersRoot: string): string[] {
  const out: string[] = [];
  const re = /#include\s+"([^"]+)"/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(strippedText)) !== null) {
    const rel = m[1];
    if (rel.startsWith('<') || rel.includes('..') === false) continue; // only ../ escapes matter here
    const abs = path.resolve(baseDir, rel);
    const relRoot = path.relative(shadersRoot, abs);
    if (relRoot.startsWith('..') || path.isAbsolute(relRoot)) continue;
    if (fs.existsSync(abs) && fs.statSync(abs).isFile()) out.push(abs);
  }
  return out;
}

/** Token-paste (`##`) defense (round-7 battle-test finding): macro bodies like
 *  `#define PASS_DOWNSAMPLE(i) ... PS_Downsample##i` or template bodies like
 *  `CMath_GetGradient_FLT##LENGTH` instantiate call/entry-point references
 *  whose FULL text never appears in source, so the textual liveness scan
 *  cannot see them. Collect every identifier that immediately precedes a
 *  `##`; a function whose name (with trailing instance digits stripped) is
 *  such a paste prefix MUST be suppressed from candidacy. */
function collectPastePrefixes(stripped: string): Set<string> {
  const out = new Set<string>();
  const re = /([A-Za-z_][A-Za-z0-9_]*)\s*##/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(stripped)) !== null) out.add(m[1]);
  return out;
}

const stripInstanceDigits = (name: string): string => name.replace(/[0-9]+$/, '');

/** `#if`/`#else`/`#endif` boundary brace-depth pre-scan (round-7 battle-test
 *  finding): when a boundary does not preserve brace depth, braces are shared
 *  or split across preprocessor branches and linear (non-preprocessor-aware)
 *  span parsing is unreliable — the file's functions must be suppressed from
 *  candidacy. Conservative: only suppresses, never fabricates. */
function fileHasSharedBraceConditionals(stripped: string): boolean {
  const stack: number[] = [];
  let depth = 0;
  for (const raw of stripped.split('\n')) {
    const s = raw.trim();
    if (s.startsWith('#')) {
      const tok = s.split(/\s+/)[0] ?? s;
      if (tok === '#if' || tok === '#ifdef' || tok === '#ifndef') stack.push(depth);
      else if ((tok === '#else' || tok === '#elif') && (stack.length === 0 || depth !== stack[stack.length - 1])) return true;
      else if (tok === '#endif' && (stack.length === 0 || depth !== stack.pop()!)) return true;
      continue;
    }
    let inStr = false;
    for (let i = 0; i < raw.length; i++) {
      const c = raw[i];
      if (inStr) {
        if (c === '\\') { i++; continue; }
        if (c === '"') inStr = false;
      } else if (c === '"') inStr = true;
      else if (c === '{') depth++;
      else if (c === '}') depth--;
    }
  }
  return depth !== 0 || stack.length > 0;
}

// --------------------------------------------------------------------- core --
export function collectDeadShaderFunctions(
  shadersRoot: string,
  fixturesRoot: string | null,
  opts: { excludeGroups?: string[]; onlyGroup?: string | null } = {},
): AuditResult {
  const cfg = loadConfigs(undefined);
  const all = discoverGroups(cfg, shadersRoot);
  const exclude = new Set(opts.excludeGroups ?? []); // round-13: EchelonFX in mandate scope; callers opt out via --except
  const groups = all.filter((g) => !exclude.has(g.name) && (opts.onlyGroup == null || g.name === opts.onlyGroup));
  const notes: string[] = [];

  // Discover root-header files (the _root pseudo-group's definition set).
  const rootFiles = walkShaderFiles(shadersRoot).filter((f) => path.dirname(f) === path.resolve(shadersRoot));
  const isRootGroup = (g: { name: string }) => g.name === '_root';

  // Parse every definition file once; collect FnDefs per group.
  const strippedCache = new Map<string, string>();
  const startsCache = new Map<string, number[]>();
  const stripOf = (f: string): string => {
    let t = strippedCache.get(f);
    if (t === undefined) {
      t = stripComments(readFileText(f));
      strippedCache.set(f, t);
      startsCache.set(f, lineStartsOf(t));
    }
    return t;
  };
  const startsOf = (f: string): number[] => {
    stripOf(f);
    return startsCache.get(f)!;
  };

  interface GroupAnalysis {
    name: string;
    defs: FnDef[];
    poolFiles: Set<string>; // absolute paths whose (stripped) text counts as reference pool
    fixtureFiles: Set<string>; // subset of poolFiles that are header-harness fixtures
  }
  const analyses: GroupAnalysis[] = [];

  for (const g of groups) {
    const defFiles = isRootGroup(g) ? rootFiles : walkShaderFiles(g.dir);
    const defs: FnDef[] = [];
    for (const f of defFiles) {
      const stripped = stripOf(f);
      const mod = parseModule(stripped, f);
      const starts = startsOf(f);
      // Derailment guards (round-7 battle-test finding): the FX scanner is
      // not preprocessor-aware, so braces SHARED across #if/#else branches
      // (e.g. `#if A ... { #else ... { #endif ... }`) make skipBraced run
      // past the real function end and swallow subsequent declarations —
      // entry points then look dead. Conservative defense: exclude a
      // function from candidacy when (a) its span covers a `technique`
      // keyword occurrence, (b) the file declares techniques in source but
      // the parser saw none, or (c) its span contains another parsed
      // function's span (runaway nesting). Never fabricates findings — only
      // suppresses suspects.
      const techOffsets: number[] = [];
      const techRe = /\btechnique\b/g;
      let tm: RegExpExecArray | null;
      while ((tm = techRe.exec(stripped)) !== null) techOffsets.push(tm.index);
      const techniquesUnparsed = techOffsets.length > 0 && mod.techniques.length === 0;
      const sharedBraces = fileHasSharedBraceConditionals(stripped);
      const fns = mod.functions;
      const pastePrefixes = collectPastePrefixes(stripped);
      // Pass-state assignment scanner: a parsed "function" whose body contains
      // `PixelShader =` / `VertexShader =` / `ComputeShader =` is a mis-parsed
      // TECHNIQUE BODY (parser derailment) — its span would otherwise cover
      // the pass entry-point references and the fixpoint would transitively
      // kill live entry points (MaxG3D HDRBloom battle-test finding).
      const passStateRe = /\b(Pixel|Vertex|Compute)Shader\s*=/;
      for (let fi = 0; fi < fns.length; fi++) {
        const fn = fns[fi];
        let unreliable: string | undefined;
        if (sharedBraces) {
          unreliable = 'file has braces shared/split across #if branches; linear span parsing unreliable';
        } else if (pastePrefixes.has(fn.name) || (fn.name !== stripInstanceDigits(fn.name) && pastePrefixes.has(stripInstanceDigits(fn.name)))) {
          unreliable = 'name matches a ## token-paste prefix (macro-instantiated references are invisible to the textual scan)';
        } else if (passStateRe.test(stripped.slice(fn.declStart, fn.bodyEnd + 1)) || /^\s*technique\b/.test(stripped.slice(fn.declStart, fn.declStart + 32))) {
          unreliable = 'span is a technique body mis-parsed as a function (pass-state assignment inside span)';
        } else if (techniquesUnparsed) {
          unreliable = 'file declares technique(s) but parser saw none (preprocessor-shared braces)';
        } else if (techOffsets.some((o) => o > fn.bodyStart && o < fn.bodyEnd)) {
          unreliable = 'function span covers a technique keyword (runaway brace span)';
        } else {
          for (let fj = 0; fj < fns.length; fj++) {
            if (fj === fi) continue;
            const o = fns[fj];
            if (o.bodyStart > fn.bodyStart && o.bodyEnd < fn.bodyEnd) {
              unreliable = `span contains ${o.name}'s span (runaway brace span)`;
            }
          }
        }
        defs.push({
          group: g.name,
          file: f,
          rel: path.relative(shadersRoot, f),
          name: fn.name,
          line: fn.line,
          declStart: lineStartFor(starts, fn.line),
          bodyEnd: fn.bodyEnd,
          unreliable,
        });
      }
    }
    const poolFiles = new Set<string>(defFiles);
    const fixtureFiles = new Set<string>();
    // Header-harness fixtures prove test-only liveness; their text counts in
    // the pool (conservative) and is tracked for the fixture-only class.
    if (fixturesRoot) {
      const fdir = path.join(fixturesRoot, g.name);
      for (const f of walkShaderFiles(fdir)) {
        poolFiles.add(f);
        fixtureFiles.add(f);
      }
    }
    // Cross-group include closure: any `#include "../..."` escaping the group
    // directory pulls the included file's text into the pool.
    if (!isRootGroup(g)) {
      for (const f of [...poolFiles]) {
        const stripped = stripOf(f);
        for (const abs of externalIncludes(stripped, path.dirname(f), shadersRoot)) {
          poolFiles.add(abs);
        }
      }
    }
    analyses.push({ name: g.name, defs, poolFiles, fixtureFiles });
  }

  // The _root group's functions may be referenced from ANY group (root headers
  // are included tree-wide) — widen its pool to the whole production tree plus
  // every group's fixtures.
  const productionAll = new Set<string>(rootFiles);
  for (const g of all) {
    if (exclude.has(g.name) && g.name !== '_root') continue; // excluded groups' files cannot reference root helpers either way; keep pool tight
    for (const f of walkShaderFiles(g.dir)) productionAll.add(f);
    if (fixturesRoot) {
      for (const f of walkShaderFiles(path.join(fixturesRoot, g.name))) productionAll.add(f);
    }
  }

  // Word-boundary occurrence scan with span awareness.
  const occurrencesOf = (name: string, pool: Set<string>): { file: string; idx: number }[] => {
    const occ: { file: string; idx: number }[] = [];
    const re = new RegExp(`\\b${name.replace(/\$/g, '\\$')}\\b`, 'g');
    for (const f of pool) {
      const text = stripOf(f);
      let m: RegExpExecArray | null;
      re.lastIndex = 0;
      while ((m = re.exec(text)) !== null) occ.push({ file: f, idx: m.index });
    }
    return occ;
  };

  const dead = new Set<string>(); // keys: group \0 file \0 name
  const fixtureOnly = new Set<string>();
  let functionCount = 0;
  let defFileCount = 0;
  const keyOf = (d: FnDef): string => `${d.group}\u0000${d.rel}\u0000${d.name}\u0000${d.line}`;

  for (const a of analyses) {
    defFileCount += new Set(a.defs.map((d) => d.file)).size;
    if (a.defs.length === 0) continue;
    functionCount += a.defs.length;
    const pool = isRootGroup({ name: a.name }) ? productionAll : a.poolFiles;
    // Occurrences per definition (cache per distinct name: overloads share).
    const occByName = new Map<string, { file: string; idx: number }[]>();
    const occFor = (name: string) => {
      let o = occByName.get(name);
      if (o === undefined) {
        o = occurrencesOf(name, pool);
        occByName.set(name, o);
      }
      return o;
    };
    const eligible = a.defs.filter((d) => !d.unreliable);
    // External refs per def (outside its own decl..body span).
    const extRefs = new Map<FnDef, { file: string; idx: number }[]>();
    for (const d of eligible) {
      const selfKey = d.file;
      const ext = occFor(d.name).filter((o) => !(o.file === selfKey && o.idx >= d.declStart && o.idx <= d.bodyEnd));
      extRefs.set(d, ext);
    }
    // Fixpoint: dead iff all external refs lie within the span of another def
    // (same group) that is itself dead (or there are none).
    const spansByFile = new Map<string, FnDef[]>();
    for (const d of eligible) {
      if (!spansByFile.has(d.file)) spansByFile.set(d.file, []);
      spansByFile.get(d.file)!.push(d);
    }
    let changed = true;
    while (changed) {
      changed = false;
      for (const d of eligible) {
        if (dead.has(keyOf(d))) continue;
        const ext = extRefs.get(d)!;
        const onlyInDead = ext.every((o) => {
          const covering = (spansByFile.get(o.file) ?? []).find(
            (x) => x !== d && o.idx >= x.declStart && o.idx <= x.bodyEnd,
          );
          return covering !== undefined && dead.has(keyOf(covering));
        });
        if (onlyInDead) {
          dead.add(keyOf(d));
          changed = true;
        }
      }
    }
    // fixture-only class: alive, but every external ref is inside a fixture file.
    for (const d of eligible) {
      if (dead.has(keyOf(d))) continue;
      if (a.fixtureFiles.size === 0) continue;
      const ext = extRefs.get(d)!;
      if (ext.length === 0) continue; // covered by fixpoint above (already dead)
      const allInFixtures = ext.every((o) => a.fixtureFiles.has(o.file));
      if (allInFixtures) fixtureOnly.add(keyOf(d));
    }
  }

  const byRel = (x: FnFinding, y: FnFinding): number =>
    x.group.localeCompare(y.group) || x.file.localeCompare(y.file) || x.line - y.line || x.name.localeCompare(y.name);

  const deadList: FnFinding[] = [];
  const fixtureOnlyList: FnFinding[] = [];
  const contractRequiredList: FnFinding[] = [];
  const rawCache = new Map<string, string[]>();
  const suppressed: string[] = [];
  for (const a of analyses) {
    for (const d of a.defs) {
      if (d.unreliable) {
        suppressed.push(`${d.group}/${d.rel}:${d.line} ${d.name} — ${d.unreliable}`);
        continue;
      }
      if (dead.has(keyOf(d))) {
        // Contract-pinned Core API: zero live callers, but a source marker
        // documents that the function is required verbatim by a contract
        // gate. Info class, never a removal candidate (the contract gate
        // outranks liveness for framework API).
        let rawLines = rawCache.get(d.file);
        if (rawLines === undefined) {
          rawLines = readFileText(d.file).split('\n');
          rawCache.set(d.file, rawLines);
        }
        if (precedingCommentHasMarker(rawLines, d.line))
          contractRequiredList.push({ group: d.group, file: d.rel, line: d.line, name: d.name });
        else deadList.push({ group: d.group, file: d.rel, line: d.line, name: d.name });
      }
      else if (fixtureOnly.has(keyOf(d)))
        fixtureOnlyList.push({ group: d.group, file: d.rel, line: d.line, name: d.name });
    }
  }
  deadList.sort(byRel);
  fixtureOnlyList.sort(byRel);
  contractRequiredList.sort(byRel);

  return {
    groupsScanned: analyses.map((a) => a.name).sort(),
    defFileCount,
    functionCount,
    dead: deadList,
    fixtureOnly: fixtureOnlyList,
    contractRequired: contractRequiredList,
    suppressed: suppressed.sort(),
    notes,
  };
}

// ---------------------------------------------------------------- self-test --
// Deterministic assertion suite over a synthetic tree (real parser, real
// files — no mocks). Build → audit → assert → cleanup, always.
export function runSelfTest(): boolean {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'deadfn-'));
  let ok = true;
  const fail = (msg: string): void => {
    ok = false;
    console.error(`self-test FAIL: ${msg}`);
  };
  try {
    const shaders = path.join(tmp, 'Shaders');
    const fixtures = path.join(tmp, 'Fixtures');
    // Group A: all liveness shapes.
    fs.mkdirSync(path.join(shaders, 'A'), { recursive: true });
    fs.writeFileSync(
      path.join(shaders, 'A', 'a.fx'),
      [
        'float dead_simple() { return 1.0; }',
        'float dead_recursive(int n) { return n <= 0 ? 0.0 : dead_recursive(n - 1); }',
        'float live_entry() { return dead_simple() + 2.0; }', // live via technique entry point
        'float live_via_macro_body() { return 3.0; }',
        'float dead_callee() { return 4.0; }',
        'float dead_caller() { return dead_callee(); }', // uncalled helper chain -> both dead
        'float uncalled_helper() { return 5.0; }', // zero refs at all
        '#define USE_LIVE_VIA_MACRO live_via_macro_body()',
        'technique T { pass P { PixelShader = live_entry; } }',
      ].join('\n'),
    );
    // Group B: fixture-only liveness + string-literal conservatism.
    fs.mkdirSync(path.join(shaders, 'B'), { recursive: true });
    fs.writeFileSync(
      path.join(shaders, 'B', 'b.fx'),
      ['float fixture_alive() { return 1.0; }', 'float string_alive() { return 2.0; }', 'technique T { pass P { PixelShader = string_alive; } }'].join(
        '\n',
      ),
    );
    fs.mkdirSync(path.join(fixtures, 'B'), { recursive: true });
    fs.writeFileSync(path.join(fixtures, 'B', 'b_Harness.fx'), ['#include "ReShade.fxh"', 'float4 PS() : SV_Target { return float4(fixture_alive(), 0, 0, 1); }'].join('\n'));
    // Root group: tree-wide liveness of a root-header helper.
    fs.writeFileSync(path.join(shaders, 'Root.fxh'), ['float root_helper() { return 7.0; }', 'float root_dead() { return 8.0; }'].join('\n'));
    fs.writeFileSync(path.join(shaders, 'A', 'uses_root.fxh'), ['#include "../Root.fxh"', 'float use_root() { return root_helper(); }'].join('\n'));
    // Comment-only mention must NOT count (comments are stripped).
    fs.writeFileSync(path.join(shaders, 'B', 'comment.fxh'), ['// string_alive mentioned in a comment only', 'float dead_in_comment() { return 9.0; }'].join('\n'));
    // Group C: contract-required classification. A zero-live function whose
    // contiguous `//` block above carries the marker is info, not dead; a
    // marker separated from the declaration by a blank line does NOT count.
    fs.mkdirSync(path.join(shaders, 'C'), { recursive: true });
    fs.writeFileSync(
      path.join(shaders, 'C', 'c.fx'),
      [
        '// pinned gate helper',
        '// contract-required: Core API pinned by a contract gate',
        'float contract_pinned() { return 1.0; }',
        '',
        '// detached marker below must not classify',
        '// contract-required: not contiguous with the declaration',
        '',
        'float contract_detached() { return 2.0; }',
        '',
        'float plain_dead() { return 3.0; }',
      ].join('\n'),
    );

    const res = collectDeadShaderFunctions(shaders, fixtures, {});
    const deadKeys = new Set(res.dead.map((d) => `${d.group}/${d.file.replace(/\\/g, '/')}:${d.name}`));
    // Keys are `<group>/<rel>:<name>`; for regular groups rel already carries
    // the group directory prefix, for the _root pseudo-group it does not.
    const deadOf = (group: string, rel: string, name: string): string => `${group}/${rel}:${name}`;
    // dead_simple is called by live_entry (live entry point) -> alive;
    // dead_recursive references only itself -> dead; dead_callee is referenced
    // only by dead_caller -> both dead via the fixpoint; uncalled_helper has
    // zero references -> dead.
    const mustDead = [deadOf('A', 'A/a.fx', 'dead_recursive'), deadOf('A', 'A/a.fx', 'dead_callee'), deadOf('A', 'A/a.fx', 'dead_caller'), deadOf('A', 'A/a.fx', 'uncalled_helper'), deadOf('B', 'B/comment.fxh', 'dead_in_comment'), deadOf('_root', 'Root.fxh', 'root_dead')];
    for (const m of mustDead) if (!deadKeys.has(m)) fail(`expected dead: ${m} (got dead=[${[...deadKeys].join(', ')}])`);
    const mustAlive = [deadOf('A', 'A/a.fx', 'dead_simple'), deadOf('A', 'A/a.fx', 'live_entry'), deadOf('A', 'A/a.fx', 'live_via_macro_body'), deadOf('B', 'B/b.fx', 'string_alive'), deadOf('_root', 'Root.fxh', 'root_helper')];
    for (const m of mustAlive) if (deadKeys.has(m)) fail(`expected alive: ${m}`);
    // fixture-only: fixture_alive lives only via the fixture.
    const fo = res.fixtureOnly.find((f) => f.name === 'fixture_alive');
    if (!fo) fail(`expected fixture-only: fixture_alive (got [${res.fixtureOnly.map((f) => f.name).join(', ')}])`);
    // string_alive is referenced from a technique pass — must be alive and NOT fixture-only.
    if (res.fixtureOnly.some((f) => f.name === 'string_alive')) fail('string_alive must not be fixture-only');
    // contract-required: contiguous marker above the declaration classifies as
    // info; a detached marker or no marker stays dead.
    const cr = res.contractRequired.find((f) => f.name === 'contract_pinned');
    if (!cr) fail(`expected contract-required: contract_pinned (got [${res.contractRequired.map((f) => f.name).join(', ')}])`);
    if (res.dead.some((f) => f.name === 'contract_pinned')) fail('contract_pinned must not be dead');
    if (res.contractRequired.some((f) => f.name === 'contract_detached')) fail('contract_detached marker is not contiguous — must stay dead');
    if (!res.dead.some((f) => f.name === 'contract_detached')) fail('expected dead: contract_detached');
    if (!res.dead.some((f) => f.name === 'plain_dead')) fail('expected dead: plain_dead');
    // Determinism: run twice, byte-identical JSON.
    const res2 = collectDeadShaderFunctions(shaders, fixtures, {});
    if (JSON.stringify(res) !== JSON.stringify(res2)) fail('determinism: two runs differ');
    // --group restriction honored.
    const resOnlyA = collectDeadShaderFunctions(shaders, fixtures, { onlyGroup: 'A' });
    if (resOnlyA.groupsScanned.length !== 1 || resOnlyA.groupsScanned[0] !== 'A') fail('--group restriction');
    if (resOnlyA.dead.some((d) => d.group !== 'A')) fail('--group leaked other groups');
    // --except honored.
    const resExcl = collectDeadShaderFunctions(shaders, fixtures, { excludeGroups: ['A'] });
    if (resExcl.dead.some((d) => d.group === 'A')) fail('--except did not exclude group A');
    // Token-paste defense: an entry point instantiated via `PS_Down##i` and a
    // template-defined helper via `GetG_FLT##N` must be suppressed, not dead.
    fs.mkdirSync(path.join(shaders, 'P'), { recursive: true });
    fs.writeFileSync(
      path.join(shaders, 'P', 'p.fx'),
      [
        'void PS_Down1(float4 pos : SV_Position, float2 uv : TEXCOORD, out float4 o : SV_Target0) { o = 0; }',
        'float GetG_FLT1(float x) { return x; }',
        'float unreferenced_helper() { return 2.0; }',
        'void PS_Live(float4 pos : SV_Position, float2 uv : TEXCOORD, out float4 o : SV_Target0) { o = 0; }',
        '#define PASS_DOWNSAMPLE(i) pass { PixelShader = PS_Down##i; }',
        '#define TEMPLATE_G(N) float GetG_FLT##N(float x) { return x; }',
        'TEMPLATE_G(1)',
        'technique T { pass { PixelShader = PS_Live; } PASS_DOWNSAMPLE (1) }',
      ].join('\n'),
    );
    const resP = collectDeadShaderFunctions(shaders, fixtures, { onlyGroup: 'P' });
    const deadP = new Set(resP.dead.map((d) => d.name));
    if (deadP.has('PS_Down1')) fail('token-paste guard: PS_Down##i entry point must be suppressed, not dead');
    if (deadP.has('GetG_FLT1')) fail('token-paste guard: GetG_FLT##N template instantiation must be suppressed, not dead');
    if (!deadP.has('unreferenced_helper')) fail('token-paste guard must not suppress plain functions');
    // Technique-body defense: a technique mis-parsed as a function must not
    // cover its entry-point references (fixpoint transitive-kill guard).
    fs.mkdirSync(path.join(shaders, 'T'), { recursive: true });
    fs.writeFileSync(
      path.join(shaders, 'T', 't.fx'),
      [
        'float4 EntryPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target { return 0; }',
        'float plain_dead() { return 1.0; }',
        'technique T1 < ui_label = "T1"; > { pass P { PixelShader = EntryPS; } }',
      ].join('\n'),
    );
    const resT = collectDeadShaderFunctions(shaders, fixtures, { onlyGroup: 'T' });
    const deadT = new Set(resT.dead.map((d) => d.name));
    if (deadT.has('EntryPS')) fail('technique-body guard: entry point covered by mis-parsed technique must stay alive');
    if (!deadT.has('plain_dead')) fail('technique-body guard must not suppress plain dead functions');
  } catch (e) {
    fail(`exception: ${e instanceof Error ? e.stack : String(e)}`);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
  if (ok) console.log('audit-shader-dead-functions self-test: all assertions passed');
  return ok;
}

// ------------------------------------------------------------------- driver --
// Guard: only run when executed directly. Importing this module must NOT
// trigger the tree run (import-safety convention).
if (import.meta.main) {
  const { exceptGroups, onlyGroup, selfTest } = parseArgs();
  if (selfTest) {
    process.exit(runSelfTest() ? 0 : 1);
  }
  const cfg = loadConfigs(undefined);
  const shadersRoot = path.resolve(cfg.shadersRoot);
  const fixturesRoot = path.resolve(path.join(import.meta.dir, '..', 'fixtures', 'header-harnesses'));
  const res = collectDeadShaderFunctions(shadersRoot, fixturesRoot, { excludeGroups: [...exceptGroups], onlyGroup });
  console.log(
    `shader dead-function audit — ${res.groupsScanned.length} group(s), ${res.functionCount} function(s) in ${res.defFileCount} definition file(s)`,
  );
  console.log(res.dead.length === 0 ? 'no dead functions' : 'dead functions:');
  for (const d of res.dead) console.log(`  [${d.group}] ${d.file}:${d.line}  ${d.name}`);
  console.log(res.fixtureOnly.length === 0 ? 'no fixture-only functions' : 'fixture-only (test-only liveness; info):');
  for (const d of res.fixtureOnly) console.log(`  [${d.group}] ${d.file}:${d.line}  ${d.name}`);
  console.log(res.contractRequired.length === 0 ? 'no contract-required functions' : 'contract-required (pinned Core API; info, not dead):');
  for (const d of res.contractRequired) console.log(`  [${d.group}] ${d.file}:${d.line}  ${d.name}`);
  if (res.suppressed.length > 0) {
    console.log(`suppressed suspects (parser-derailment guards; never findings): ${res.suppressed.length}`);
    for (const s of res.suppressed) console.log(`  ${s}`);
  }
}
