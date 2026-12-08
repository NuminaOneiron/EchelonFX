/**
 * audit-ui-annotations.ts — tree-wide UI-annotation + uniform-liveness audit
 * (requirements 4, 5, 8, 10, 11 support; hardening round 3).
 *
 * Reuses the harness's own FX parser and dependency resolution (fxlang.ts,
 * deps.ts, config.ts, sandbox.ts) so results are exactly as authoritative as
 * the harness gates — no re-implementation, no comment-induced false positives
 * (the parser strips comments with offsets preserved).
 *
 * Semantics verified against the official ReShade effect-syntax reference
 * (crosire/reshade-shaders REFERENCE.md, slim branch):
 *   - ui_min/ui_max: REQUIRED when ui_type = "drag" or "slider"
 *   - ui_items:      REQUIRED when ui_type = "combo" or "radio"; each item is
 *                    terminated with a '\0' character
 *   - ui_type:       input | drag | slider | combo (int) | radio (int) |
 *                    color (vector) | button (bool)
 *   - ui_text:       adds a text block above the widget (documentation blocks)
 *   - ui_tooltip:    hover description for a variable
 *
 * Audits:
 *   A. uniform-docs     : user-facing, non-doc uniforms missing ui_tooltip.
 *   B. numeric-range    : numeric uniforms without ui_min/ui_max. For
 *                         ui_type="drag"/"slider" these are REQUIRED by the
 *                         official reference (finding kinds
 *                         missing-ui-min-required / missing-ui-max-required);
 *                         for untyped numerics they are usability findings
 *                         (missing-ui-min / missing-ui-max). bool, color,
 *                         combo, radio and source-bound uniforms are exempt;
 *                         documentation blocks (ui_text) are exempt.
 *   C. ui-items         : ui_type="combo"/"radio" without ui_items (official
 *                         requirement); interior empty entries; legacy
 *                         comma-separated item lists (official separator is
 *                         '\0' — comma lists render as a single label);
 *                         ui_items on non-combo/non-radio uniforms (ignored
 *                         by ReShade). Trailing-terminator normalization:
 *                         "A\0B\0C\0" == 3 items; only interior empties are
 *                         defects.
 *   D. unused-uniforms  : uniforms never referenced outside their own
 *                         declaration (comments stripped; string literals are
 *                         conservatively treated as uses). Uniforms with a
 *                         ui_bind annotation are addon-bridge consumed (alive).
 *                         Uniforms whose declaration carries ui_text are
 *                         intentional UI documentation blocks -> reported as
 *                         the separate info kind 'doc-uniform', not dead code.
 *                         .fxh-declared uniforms are scanned against every
 *                         file that shares a translation unit with them —
 *                         direct includers AND all sibling headers transitively
 *                         included by each includer (round-6 fix: the previous
 *                         direct-includers-only scan mis-flagged live uniforms
 *                         whose only reader lives in a sibling header, e.g.
 *                         CRT-Royale lcd_gamma read via gamma-management.fxh).
 *                         Source-bound uniforms ARE included (an unread source
 *                         uniform is dead code).
 *   E. macro-generated  : a uniform whose NAME is a function-like macro
 *                         invocation (`uniform int APPEND_VERSION_SUFFIX(version)`) —
 *                         ReShade expands the name at compile time, so the
 *                         parsed annotation block cannot be trusted for widget
 *                         findings (APPEND_VERSION_SUFFIX carries ui_text and is
 *                         a doc block, but the unexpanded parse produced bogus
 *                         tooltip/range/liveness findings). Reported once as the
 *                         info kind 'macro-generated-name' and skipped.
 *
 * Known conservative blind spot (documented for triagers):
 *   token-pasted macro references (name##suffix) are not detected as uses;
 *   audit runs are triaged manually before any action.
 *
 * Documented declines (round-12 codification): findings matching
 * DOCUMENTED_DECLINES below print with a 'DECLINED:' reason and are excluded
 * from the summary count (they remain visible per line, so residue is
 * self-documenting in every run instead of requiring worklog archaeology).
 * Each rule carries its written proof reference. Adding a decline requires a
 * written proof in docs/LIMITATIONS.md first — declines are never a silence
 * mechanism for unadjudicated findings.
 *
 * Usage:
 *   bun scripts/audit-ui-annotations.ts                 tree audit (all groups)
 *   bun scripts/audit-ui-annotations.ts --except NAME   exclude a group (repeatable)
 *   bun scripts/audit-ui-annotations.ts --group NAME    restrict to one group
 *   bun scripts/audit-ui-annotations.ts --self-test     deterministic assertion suite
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
import { stripComments, parseFile } from '../tools/harness/src/fxlang.ts';
import type { ParsedModule } from '../tools/harness/src/fxlang.ts';

// ---------------------------------------------------------------- arguments --
// Parsed inside the driver, never at module top level: importing this module
// must not see the importer's argv (import-safety convention, round-4/5).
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
      console.error('usage: audit-ui-annotations.ts [--except NAME]... [--group NAME] [--self-test]');
      process.exit(2);
    }
  }
  return { exceptGroups, onlyGroup, selfTest };
}

// ------------------------------------------------------- documented declines --
// Written-proof declines: see docs/LIMITATIONS.md (ninth pass, round 6
// uniform-liveness triage) and worklog R3/R6/R12. Matching is exact on group,
// codebase-relative file suffix, uniform name (or namePrefix for a class),
// and finding kind.
interface DeclineRule {
  group: string;
  fileSuffix: string;
  kind: FindingKind;
  name?: string;
  namePrefix?: string;
  reason: string;
}

const DOCUMENTED_DECLINES: DeclineRule[] = [
  // Round-6 named declines (each zero-read proven tree-wide, declined per
  // written proof; do not re-apply):
  { group: 'Glaymare', fileSuffix: 'Glamayre_Fast_Effects.fx', kind: 'unused', name: 'show_color_space',
    reason: 'intentional autodetect status widget (#if BUFFER_COLOR_SPACE display; removal would delete a user-visible control)' },
  { group: 'GShade-Shaders', fileSuffix: 'Clarity2.fx', kind: 'unused', name: 'PreprocessorDefinitions',
    reason: 'GShade UI convention (preset-declared define surface, not shader state)' },
  { group: 'iMMERSE', fileSuffix: 'MartysMods_LAUNCHPAD.fx', kind: 'unused', name: 'FRAMECOUNT',
    reason: 'upstream parked-pass scaffold; its only reader sits in the upstream-commented StateCounterTex block' },
  { group: 'ZN', fileSuffix: 'ZN_DAMP_RT.fx', kind: 'unused', name: 'SHADOW',
    reason: 'in-code contract comment pins these uniforms for preset/UI-layout stability' },
  { group: 'ZN', fileSuffix: 'ZN_DAMP_RT.fx', kind: 'unused', name: 'ENABLE_Z_THK',
    reason: 'in-code contract comment pins these uniforms for preset/UI-layout stability' },
  { group: 'ZN', fileSuffix: 'ZN_DAMP_RT.fx', kind: 'unused', name: 'SHADOW_BIAS',
    reason: 'in-code contract comment pins these uniforms for preset/UI-layout stability' },
  // Round-3/6 class decline (round-12 extension): the vendored CobraFX
  // upstream utility header's MODE-1 feature kit. The only includer in this
  // tree (Greyscale.fx) compiles the header with COBRA_UTL_MODE 0 then 2, so
  // the #if (COBRA_UTL_MODE == 1) branch never compiles here (zero runtime/UI
  // footprint); the uniforms parameterize upstream MODE-1 effects that are
  // not part of this tree — removing them would fork the vendored header.
  // Round-6 removed the two members that were dead even upstream
  // (UI_ShowMask/UI_ShowSelectedHue, never-wired toggles) and byte-verified
  // these neighbors kept.
  { group: 'CobraFX', fileSuffix: 'CobraUtility.fxh', kind: 'unused', namePrefix: 'UI_',
    reason: 'vendored upstream MODE-1 feature kit (branch never compiled in this tree; zero runtime footprint; removal would fork the vendor header)' },
];

function matchDecline(f: UniformFinding): DeclineRule | null {
  for (const r of DOCUMENTED_DECLINES) {
    if (r.group !== f.group || r.kind !== f.kind) continue;
    if (!f.file.endsWith(r.fileSuffix)) continue;
    if (r.name !== undefined ? r.name === f.name : (r.namePrefix !== undefined && f.name.startsWith(r.namePrefix))) return r;
  }
  return null;
}

// ------------------------------------------------------------------ helpers --
const NUMERIC_TYPE = /^(int|uint|float|half|double|fixed)([234])?$/;
const NUL_SEP = /\x00|\\0/;

function firstNumber(v: string | undefined): number {
  if (v === undefined) return NaN;
  const n = Number((v.split(',')[0] ?? '').trim());
  return Number.isFinite(n) ? n : NaN;
}

/** An annotation value counts as present when non-empty — including macro
 *  references (e.g. `ui_max = BUFFER_WIDTH`), which ReShade resolves at
 *  compile time and are valid per the official reference. */
function annotationPresent(v: string | undefined): boolean {
  return v !== undefined && v.trim() !== '';
}

/**
 * Expand the official ReShadeUI.fxh uniform-widget macros before parsing.
 * Every `__UNIFORM_<CLASS>_<TYPE>` token expands to `ui_type = "<class>";`
 * (verified against Shaders/ReShadeUI.fxh: INPUT→input, DRAG→drag,
 * SLIDER→slider, COMBO→combo, RADIO→radio, COLOR→color, BUTTON→button;
 * the _<TYPE> suffix only selects the overload and does not change the
 * widget class). Without this pre-pass the parser cannot see the ui_type
 * these macros provide, which produced systematic false positives
 * (items-non-combo, missing ranges) on every effect using the official
 * macros. Applied identically in tree mode and self-test.
 */
export function expandUniformUiMacros(text: string): string {
  return text.replace(
    /\b__UNIFORM_(INPUT|DRAG|SLIDER|COMBO|RADIO|COLOR|BUTTON)_(?:ANY|BOOL[1-4]|INT[1-4]|FLOAT[1-4])\b/g,
    (_m, cls: string) => `ui_type = "${cls.toLowerCase()}";`,
  );
}

function countRefs(strippedText: string, name: string): number {
  const re = new RegExp(`\\b${name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\b`, 'g');
  return (strippedText.match(re) ?? []).length;
}

export type FindingKind =
  | 'missing-tooltip'
  | 'missing-ui-min' | 'missing-ui-max'
  | 'missing-ui-min-required' | 'missing-ui-max-required'
  | 'items-required-missing' | 'items-empty-entry' | 'items-comma-separated' | 'items-non-combo'
  | 'unused' | 'doc-uniform' | 'macro-generated-name';

/**
 * Names declared as `uniform <type> <name>(...)` — a function-like macro
 * invocation in the name position. ReShade expands these at compile time;
 * the statically parsed name and annotation block are unreliable, so the
 * uniform is reported once as 'macro-generated-name' and exempt from every
 * other finding class.
 */
export function collectMacroGeneratedUniformNames(strippedText: string): Set<string> {
  const names = new Set<string>();
  const re = /\buniform\s+(?:const\s+)?[A-Za-z_]\w*\s+([A-Za-z_]\w*)\s*\(/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(strippedText)) !== null) names.add(m[1]);
  return names;
}

/**
 * For each header in `files` (any module of a group), collect its
 * translation-unit mates: every file (effect root or header) that appears in
 * the transitive #include closure of any effect root which includes the
 * header — i.e. every file whose post-inclusion text could reference the
 * header's uniforms. `includeSet` is the group's resolved include closure;
 * `readText` returns a file's raw text (used only for its #include lines).
 * Deterministic; purely structural (no comment stripping needed here).
 */
export function buildTuMates(
  files: string[],
  includeSet: Set<string>,
  readText: (f: string) => string,
): Map<string, Set<string>> {
  const mateMap = new Map<string, Set<string>>();
  const resolve = (inc: string, includer: string): string | null => {
    const norm = inc.replace(/\\/g, '/');
    const base = norm.split('/').pop() ?? norm;
    for (const cand of includeSet) {
      if (cand.endsWith(`/${norm}`) || cand.split('/').pop() === base) return cand;
    }
    void includer;
    return null;
  };
  for (const root of files) {
    // transitive closure of root's includes (resolved against includeSet)
    const closure = new Set<string>([root]);
    const queue = [root];
    while (queue.length > 0) {
      const cur = queue.shift() as string;
      for (const m of readText(cur).matchAll(/#include\s+"([^"]+)"/g)) {
        const resolved = resolve(m[1], cur);
        if (resolved !== null && !closure.has(resolved)) {
          closure.add(resolved);
          queue.push(resolved);
        }
      }
    }
    // every header in the closure gets all OTHER closure members as mates
    for (const member of closure) {
      if (member === root) continue;
      const mates = mateMap.get(member) ?? new Set<string>();
      for (const other of closure) if (other !== member) mates.add(other);
      mateMap.set(member, mates);
    }
  }
  return mateMap;
}

export interface UniformFinding {
  group: string;
  file: string; // codebase-relative
  line: number;
  name: string;
  type: string;
  kind: FindingKind;
  detail: string;
}

/** Official ui_items splitting: NUL-separated (escaped or raw), trailing
 *  terminator normalized; comma fallback is reported separately by callers. */
export function splitUiItems(raw: string): { items: string[]; nulSeparated: boolean; hasComma: boolean } {
  const nulSeparated = NUL_SEP.test(raw);
  const hasComma = raw.includes(',');
  if (nulSeparated) {
    const parts = raw.split(NUL_SEP);
    if (parts.length > 0 && parts[parts.length - 1] === '') parts.pop();
    return { items: parts, nulSeparated, hasComma };
  }
  if (hasComma) {
    const parts = raw.split(',');
    if (parts.length > 0 && parts[parts.length - 1] === '') parts.pop();
    return { items: parts, nulSeparated, hasComma };
  }
  return { items: [raw], nulSeparated, hasComma };
}

/**
 * Audit one parsed module's uniforms.
 *   ownText    : comments-stripped text of the declaring file
 *   externTexts: comments-stripped texts of every transitive includer of the
 *                declaring file (empty array for .fx roots)
 */
export function auditModuleUniforms(
  group: string,
  file: string,
  mod: ParsedModule,
  ownText: string,
  externTexts: string[],
): UniformFinding[] {
  const findings: UniformFinding[] = [];
  const neutralOwn = ownText.replace(/ui_bind\s*=\s*"[^"]*"/g, 'ui_bind = ""');
  const neutralExtern = externTexts.map((t) => t.replace(/ui_bind\s*=\s*"[^"]*"/g, 'ui_bind = ""'));
  const declCounts = new Map<string, number>();
  for (const u of mod.uniforms) declCounts.set(u.name, (declCounts.get(u.name) ?? 0) + 1);

  const macroNames = collectMacroGeneratedUniformNames(ownText);
  for (const u of mod.uniforms) {
    const ann = u.annotations;
    const isHidden = (ann['hidden'] ?? '').toLowerCase() === 'true';
    if (isHidden) continue;
    if (macroNames.has(u.name)) {
      // function-like-macro uniform name: ReShade expands it at compile time;
      // statically parsed annotations are unreliable for every widget class.
      findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: 'macro-generated-name', detail: 'uniform name is a function-like macro invocation; ReShade expands it at compile time — widget findings unverifiable statically (skipped)' });
      continue;
    }
    const uiType = ann['ui_type'] ?? '';
    const isDocBlock = ann['ui_text'] !== undefined;
    const isCombo = uiType === 'combo' || uiType === 'radio';

    // --- A: tooltip coverage (user-facing controls; doc blocks excluded,
    //     runtime-driven source-bound uniforms excluded)
    if (!u.hasSource && !isDocBlock) {
      if (!annotationPresent(ann['ui_tooltip'])) {
        findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: 'missing-tooltip', detail: 'no ui_tooltip' });
      }
    }

    // --- B: numeric ranges
    if (!u.hasSource && !isDocBlock && NUMERIC_TYPE.test(u.type) && uiType !== 'color' && !isCombo) {
      const hasMin = annotationPresent(ann['ui_min']);
      const hasMax = annotationPresent(ann['ui_max']);
      const required = uiType === 'drag' || uiType === 'slider';
      const kMin: FindingKind = required ? 'missing-ui-min-required' : 'missing-ui-min';
      const kMax: FindingKind = required ? 'missing-ui-max-required' : 'missing-ui-max';
      if (!hasMin) {
        findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: kMin, detail: required ? 'ui_type=drag/slider requires ui_min (official ReShade reference)' : 'numeric uniform without ui_min' });
      }
      if (!hasMax) {
        findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: kMax, detail: required ? 'ui_type=drag/slider requires ui_max (official ReShade reference)' : 'numeric uniform without ui_max' });
      }
    }

    // --- C: ui_items consistency
    const itemsRaw = ann['ui_items'];
    if (itemsRaw !== undefined) {
      if (!isCombo) {
        findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: 'items-non-combo', detail: `ui_items ignored by ReShade unless ui_type="combo"/"radio" (got "${uiType || 'none'}")` });
      } else if (/^[A-Za-z_]\w*$/.test(itemsRaw.trim())) {
        // macro-built item list (e.g. ui_items = MY_ITEMS;) — resolved by the
        // preprocessor; static split is not possible, count as present.
      } else {
        const { items, nulSeparated, hasComma } = splitUiItems(itemsRaw);
        if (!nulSeparated && hasComma) {
          findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: 'items-comma-separated', detail: `ui_items uses ',' — official separator is '\\0'; ReShade renders ${items.length} label(s) from [${itemsRaw.slice(0, 60)}${itemsRaw.length > 60 ? '…' : ''}]` });
        }
        if (items.some((e) => e.trim() === '')) {
          findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: 'items-empty-entry', detail: 'empty ui_items entry (interior)' });
        }
      }
    } else if (isCombo && u.type === 'bool') {
      // official reference defines combo/radio for INTEGER variables; on bool
      // the ui_type is inert (ReShade renders a checkbox) — informational.
      findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: 'items-non-combo', detail: 'ui_type=combo/radio on a bool is inert per the official reference (combo/radio are integer-only)' });
    } else if (isCombo && !isDocBlock) {
      findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: 'items-required-missing', detail: 'ui_type=combo/radio requires ui_items (official ReShade reference)' });
    }

    // --- D: liveness
    if (ann['ui_bind'] !== undefined) {
      // consumed by the addon bridge regardless of shader references
    } else if (isDocBlock) {
      findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: 'doc-uniform', detail: 'ui_text documentation block (intentional; not dead code)' });
    } else {
      let refs = countRefs(neutralOwn, u.name);
      for (const t of neutralExtern) refs += countRefs(t, u.name);
      const declCount = declCounts.get(u.name) ?? 1;
      if (refs <= declCount) {
        findings.push({ group, file, line: u.line, name: u.name, type: u.type, kind: 'unused', detail: refs === declCount ? 'only the declaration itself' : 'zero references' });
      }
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
  const audit = (blocks: string[]): UniformFinding[] => {
    const out: UniformFinding[] = [];
    for (const b of blocks) {
      const expanded = expandUniformUiMacros(stripComments(b));
      const mod = parseFile(expanded, 'f.fx');
      out.push(...auditModuleUniforms('T', 'f.fx', mod, expanded, []));
    }
    return out;
  };
  const kindsOf = (fs: UniformFinding[], name: string) => fs.filter((f) => f.name === name).map((f) => f.kind);

  // --- splitUiItems unit behavior
  check(JSON.stringify(splitUiItems('A\\0B\\0C\\0').items) === JSON.stringify(['A', 'B', 'C']), 'split: NUL-terminated triple');
  check(JSON.stringify(splitUiItems('A\\0B\\0C').items) === JSON.stringify(['A', 'B', 'C']), 'split: unterminated tail tolerated');
  check(splitUiItems('A\\0\\0B').items.some((e) => e === ''), 'split: interior empty preserved');
  check(!splitUiItems('A,B,C').nulSeparated && splitUiItems('A,B,C').hasComma, 'split: comma detected as legacy form');
  check(splitUiItems('Single label').items.length === 1, 'split: single label');

  // --- A: tooltip coverage
  const fa = audit([
    'uniform float Brightness < ui_tooltip = " adjusts brightness "; >;',
    'uniform float Dim;',
    'uniform float Hidden < hidden = true; >;',
    'uniform int Frame < source = "framecount"; >;',
    'uniform int Doc < ui_text = "How to use this effect"; >;',
  ]);
  check(fa.filter((f) => f.kind === 'missing-tooltip').length === 1, `A: exactly 1 missing tooltip (got ${fa.filter((f) => f.kind === 'missing-tooltip').length})`);
  check(fa.filter((f) => f.kind === 'missing-tooltip').every((f) => f.name !== 'Hidden'), 'A: hidden uniform skipped');
  check(fa.filter((f) => f.kind === 'missing-tooltip').every((f) => f.name !== 'Frame'), 'A: source uniform skipped');
  check(fa.filter((f) => f.kind === 'missing-tooltip').every((f) => f.name !== 'Doc'), 'A: ui_text doc block skipped');

  // --- B: numeric ranges
  const fb = audit([
    'uniform float X < ui_min = 0.0; ui_max = 1.0; >;',
    'uniform float Y < ui_min = 0.0; >;',
    'uniform int Z;',
    'uniform bool W;',
    'uniform float3 V < ui_min = 0.0; ui_max = "1.0,1.0,1.0"; >;',
    'uniform float3 Tint < ui_type = "color"; >;',
    'uniform float S < ui_type = "slider"; >;',
    'uniform float D < ui_type = "drag"; ui_max = 5.0; >;',
    'uniform int C < ui_type = "combo"; ui_items = "A\\0B\\0"; >;',
  ]);
  const bMiss = fb.filter((f) => f.kind === 'missing-ui-min' || f.kind === 'missing-ui-max');
  check(bMiss.length === 3, `B: exactly 3 untyped range findings (got ${bMiss.length})`);
  check(kindsOf(fb, 'Z').includes('missing-ui-min') && kindsOf(fb, 'Z').includes('missing-ui-max'), 'B: Z generic pair');
  check(kindsOf(fb, 'Y').includes('missing-ui-max') && !kindsOf(fb, 'Y').includes('missing-ui-min'), 'B: Y missing ui_max only');
  check(kindsOf(fb, 'S').includes('missing-ui-min-required') && kindsOf(fb, 'S').includes('missing-ui-max-required'), 'B: slider requires both (official)');
  check(kindsOf(fb, 'D').includes('missing-ui-min-required') && !kindsOf(fb, 'D').includes('missing-ui-max-required'), 'B: drag requires missing ui_min only');
  check(bMiss.every((f) => f.name !== 'W'), 'B: bool exempt from ranges');
  check(bMiss.every((f) => f.name !== 'X' && f.name !== 'V'), 'B: fully-ranged uniforms clean (incl. vector form)');
  check(bMiss.every((f) => f.name !== 'Tint'), 'B: color exempt from ranges');
  check(bMiss.every((f) => f.name !== 'C'), 'B: combo exempt from ranges');

  // --- C: ui_items consistency
  const fc = audit([
    'uniform int Mode < ui_type = "combo"; ui_items = "A\\0B\\0C\\0"; >;',
    'uniform int Mode2 < ui_type = "combo"; ui_items = "A\\0\\0C"; >;',
    'uniform int Mode3 < ui_type = "combo"; ui_items = "A,B,C"; >;',
    'uniform int Mode4 < ui_type = "radio"; >;',
    'uniform float Mode5 < ui_items = "A\\0B\\0"; >;',
    'uniform int Mode6 < ui_type = "combo"; >;',
  ]);
  check(fc.some((f) => f.name === 'Mode2' && f.kind === 'items-empty-entry'), 'C: interior empty entry flagged');
  check(fc.some((f) => f.name === 'Mode3' && f.kind === 'items-comma-separated'), 'C: legacy comma list flagged');
  check(fc.some((f) => f.name === 'Mode4' && f.kind === 'items-required-missing'), 'C: radio without items flagged');
  check(fc.some((f) => f.name === 'Mode6' && f.kind === 'items-required-missing'), 'C: combo without items flagged');
  check(fc.some((f) => f.name === 'Mode5' && f.kind === 'items-non-combo'), 'C: items on non-combo flagged');
  check(fc.filter((f) => f.kind.startsWith('items-')).every((f) => f.name !== 'Mode'), 'C: well-formed NUL combo clean');

  // --- C: bool radio inert + doc-block combo skipped
  const fc2 = audit([
    'uniform bool Opt < ui_type = "radio"; ui_tooltip = "toggles"; > = true;',
    'uniform int DocCombo < ui_type = "radio"; ui_label = " "; ui_text = "usage notes"; >;',
  ]);
  check(fc2.some((f) => f.name === 'Opt' && f.kind === 'items-non-combo'), 'C: bool radio inert is info, not items-required');
  check(fc2.filter((f) => f.kind === 'items-required-missing').length === 0, 'C: doc-block radio combo skipped');

  // --- D: liveness
  const fd = audit([
    'uniform float Used; float4 PS() : COLOR { return Used; }',
    'uniform float Dead; float4 PS() : COLOR { return 0; }',
    'uniform float OnlyComment; // OnlyComment is mentioned here',
    'uniform float Bound < ui_bind = "OTHER_VAR"; >;',
    'uniform float Touched; float g = Touched + 1;',
    'uniform float Mentioned < ui_tooltip = "the Mentioned slider"; >;',
    'uniform int DocBlock < ui_text = "usage notes"; >;',
    'uniform float DeadSource < source = "frametime"; >;',
  ]);
  check(fd.some((f) => f.name === 'Dead' && f.kind === 'unused'), 'D: dead uniform flagged');
  check(fd.some((f) => f.name === 'OnlyComment' && f.kind === 'unused'), 'D: comment-only reference is unused');
  check(fd.some((f) => f.name === 'DocBlock' && f.kind === 'doc-uniform'), 'D: ui_text block classified as doc-uniform');
  check(fd.some((f) => f.name === 'DeadSource' && f.kind === 'unused'), 'D: unread source-bound uniform flagged');
  const fdUnused = fd.filter((f) => f.kind === 'unused');
  check(fdUnused.every((f) => f.name !== 'Used'), 'D: function-referenced uniform clean');
  check(fdUnused.every((f) => f.name !== 'Bound'), 'D: ui_bind-bound uniform kept alive');
  check(fdUnused.every((f) => f.name !== 'Touched'), 'D: global-scope-referenced uniform clean');
  check(fdUnused.every((f) => f.name !== 'Mentioned'), 'D: string-literal mention conservatively keeps alive');

  // --- D cross-file: header uniform resolved by an includer
  const mkHeaderAudit = (includer: string): UniformFinding[] => {
    const mod = parseFile(stripComments('uniform float HeaderUniform;'), 'h.fxh');
    return auditModuleUniforms('T', 'h.fxh', mod, stripComments('uniform float HeaderUniform;'), [stripComments(includer)]);
  };
  check(mkHeaderAudit('float4 PS() : COLOR { return HeaderUniform; }').every((f) => f.name !== 'HeaderUniform' || f.kind !== 'unused'),
    'D: header uniform used by includer is clean');
  check(mkHeaderAudit('float4 PS() : COLOR { return 0; }').some((f) => f.name === 'HeaderUniform' && f.kind === 'unused'),
    'D: header uniform unused across includers flagged');

  // --- macro-valued annotations count as present (resolved by ReShade)
  const fm = audit([
    'uniform float M < ui_type = "drag"; ui_min = 0; ui_max = BUFFER_WIDTH; >;',
    'uniform int MC < ui_type = "combo"; ui_items = MY_ITEMS; >;',
    'uniform float MT < ui_tooltip = TOOLTIP_MACRO; >;',
  ]);
  check(fm.filter((f) => f.name === 'M' && (f.kind.includes('ui-min') || f.kind.includes('ui-max'))).length === 0, 'B: macro ui_max counts as present');
  check(fm.filter((f) => f.name === 'MC' && f.kind === 'items-required-missing').length === 0, 'C: macro ui_items counts as present');
  check(fm.filter((f) => f.name === 'MT' && f.kind === 'missing-tooltip').length === 0, 'A: macro ui_tooltip counts as present');

  // --- official ReShadeUI.fxh macro expansion
  const fmac = audit([
    'uniform int M1 < ui_items = "A\\0B\\0"; __UNIFORM_COMBO_INT1 > = 0;',
    'uniform float M2 < __UNIFORM_SLIDER_FLOAT1 > = 0.5;',
    'uniform bool M3 < __UNIFORM_RADIO_BOOL1; ui_tooltip = "t"; > = true;',
  ]);
  check(fmac.filter((f) => f.name === 'M1' && f.kind === 'items-non-combo').length === 0, 'macro: __UNIFORM_COMBO_INT1 provides combo (no items-non-combo finding)');
  // NOTE: slider macro does NOT provide ranges — M2 must still be flagged required:
  check(fmac.some((f) => f.name === 'M2' && f.kind === 'missing-ui-min-required'), 'macro: slider still requires ranges (macro only sets ui_type)');
  check(fmac.some((f) => f.name === 'M3' && f.kind === 'items-non-combo'), 'macro: radio on bool still inert info');

  // --- E: function-like-macro uniform names are skipped with an info finding
  const fmac2 = audit([
    '#define APPEND_VERSION_SUFFIX(prefix) BUILD_UNDERSCORE_VERSION(prefix, 1, 4, 0)\n' +
    'uniform int APPEND_VERSION_SUFFIX(version) <\n\tui_text = "Version: 1.4.0";\n\tui_label = " ";\n\tui_type = "radio";\n>;',
  ]);
  check(fmac2.some((f) => f.name === 'APPEND_VERSION_SUFFIX' && f.kind === 'macro-generated-name'),
    'E: macro-generated uniform name reported once as info');
  check(fmac2.every((f) => f.name !== 'APPEND_VERSION_SUFFIX' || f.kind === 'macro-generated-name'),
    'E: macro-generated uniform exempt from tooltip/range/items/liveness findings');
  check(audit(['uniform float NormalUniform < ui_tooltip = "x"; >;']).every((f) => f.kind !== 'macro-generated-name'),
    'E: normal uniforms never classified as macro-generated');

  // --- D: sibling-header liveness (TU-mates, not just direct includers)
  {
    const declText = stripComments('uniform float HeaderUniform;');
    const siblingText = stripComments('float4 SiblingPS() : COLOR { return HeaderUniform; }');
    const rootText = stripComments('float4 RootPS() : COLOR { return 0; }');
    const hmod = parseFile(declText, 'h.fxh');
    const withSibling = auditModuleUniforms('T', 'h.fxh', hmod, declText, [siblingText, rootText]);
    const withoutSibling = auditModuleUniforms('T', 'h.fxh', hmod, declText, [rootText]);
    check(withSibling.every((f) => !(f.name === 'HeaderUniform' && f.kind === 'unused')),
      'D: header uniform read only by a SIBLING header is alive (TU-mate scan)');
    check(withoutSibling.some((f) => f.name === 'HeaderUniform' && f.kind === 'unused'),
      'D: header uniform with no TU-mate reference still flagged');
  }

  // --- buildTuMates structural unit behavior (no filesystem)
  {
    const files = ['/g/root.fx', '/g/inc/common.fxh', '/g/inc/sibling.fxh'];
    const includeSet = new Set(files.slice(1));
    const texts: Record<string, string> = {
      '/g/root.fx': '#include "inc/common.fxh"\n#include "inc/sibling.fxh"',
      '/g/inc/common.fxh': '#include "sibling.fxh"',
      '/g/inc/sibling.fxh': '// leaf',
    };
    const mates = buildTuMates(files, includeSet, (f) => texts[f]);
    check(mates.get('/g/inc/common.fxh')?.has('/g/root.fx') === true, 'tuMates: includer root is a mate of its header');
    check(mates.get('/g/inc/common.fxh')?.has('/g/inc/sibling.fxh') === true, 'tuMates: transitive sibling header is a mate');
    check(mates.get('/g/inc/sibling.fxh')?.has('/g/root.fx') === true, 'tuMates: leaf header sees root + other headers');
    check(mates.get('/g/inc/sibling.fxh')?.has('/g/inc/sibling.fxh') !== true, 'tuMates: a file is never its own mate');
    check(mates.get('/g/root.fx') === undefined, 'tuMates: effect roots are not reported as header mates');
  }

  // --- determinism probe
  const src = 'uniform float A; uniform float B < ui_max = 1.0; >; float4 PS() : COLOR { return A; }';
  check(JSON.stringify(audit([src])) === JSON.stringify(audit([src])), 'determinism: identical inputs produce identical findings');

  // --- decline matcher (round-12)
  const mk = (over: Partial<UniformFinding>): UniformFinding => ({
    group: 'G', file: 'Shaders/G/x.fx', line: 1, name: 'N', type: 'float', kind: 'unused', detail: 'd', ...over,
  });
  const rCobra = DOCUMENTED_DECLINES.find((r) => r.group === 'CobraFX')!;
  check(matchDecline(mk({ group: 'CobraFX', file: 'Shaders/CobraFX/CobraUtility.fxh', name: 'UI_Lightness' })) === rCobra, 'decline: CobraFX class rule matches member by prefix');
  check(matchDecline(mk({ group: 'CobraFX', file: 'Shaders/CobraFX/CobraUtility.fxh', name: 'BFB_Something' })) === null, 'decline: prefix rule does not match foreign names');
  check(matchDecline(mk({ group: 'CobraFX', file: 'Shaders/CobraFX/Other.fxh', name: 'UI_Lightness' })) === null, 'decline: file suffix is part of the key');
  check(matchDecline(mk({ group: 'ZN', file: 'Shaders/ZN/ZN_DAMP_RT.fx', name: 'SHADOW' })) !== null, 'decline: exact-name rule matches');
  check(matchDecline(mk({ group: 'ZN', file: 'Shaders/ZN/ZN_DAMP_RT.fx', name: 'SHADOW_BIAS' })) !== null, 'decline: second exact-name rule matches');
  check(matchDecline(mk({ group: 'ZN', file: 'Shaders/ZN/ZN_DAMP_RT.fx', name: 'ENABLE_Z_THK' })) !== null, 'decline: third exact-name rule matches');
  check(matchDecline(mk({ group: 'ZN', file: 'Shaders/ZN/ZN_DAMP_RT.fx', name: 'OTHER' })) === null, 'decline: unrelated uniform stays a live finding');
  check(matchDecline(mk({ group: 'Glaymare', file: 'Shaders/Glaymare/Glamayre_Fast_Effects.fx', name: 'show_color_space' })) !== null, 'decline: Glaymare named rule');
  check(matchDecline(mk({ group: 'BFBFX', file: 'Shaders/BFBFX/bfb_inc/motion.fxh', name: 'FRAME_TIME' })) === null, 'decline: no rule for removed BFBFX uniform (it no longer exists in tree)');

  return { pass: failed.length === 0, total, failed };
}

// ------------------------------------------------------------------ tree run --
function main(argv: { exceptGroups: Set<string>; onlyGroup: string | null }): number {
  const { exceptGroups, onlyGroup } = argv;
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

  // --- pass 1: per group, parse modules + resolve header -> includer edges
  const headerIncluders = new Map<string, Set<string>>(); // abs header -> abs includers
  const groupModules = new Map<string, string[]>();       // group -> abs module files
  const groupIncludes = new Map<string, string[]>();      // group -> resolved include closure
  const modules = new Map<string, ParsedModule>();        // abs file -> parsed module
  for (const g of groups) {
    const graph = buildDependencyGraph(g, cfg.effectSearchPaths, cfg.textureSearchPaths);
    const files: string[] = [];
    for (const [file] of graph.modules) files.push(file);
    groupModules.set(g.name, files);
    groupIncludes.set(g.name, graph.includes);
    const includeSet = new Set(graph.includes.map((p) => path.resolve(p)));
    for (const f of files) {
      if (!modules.has(f)) modules.set(f, parseFile(expandUniformUiMacros(stripComments(readFileText(f))), f));
      const text = readFileText(f);
      for (const m of text.matchAll(/#include\s+"([^"]+)"/g)) {
        const inc = m[1].replace(/\\/g, '/');
        const base = path.basename(inc);
        for (const cand of includeSet) {
          if (cand.endsWith(`/${inc}`) || path.basename(cand) === base) {
            const set = headerIncluders.get(cand) ?? new Set<string>();
            set.add(f);
            headerIncluders.set(cand, set);
            break;
          }
        }
      }
    }
  }

  // --- pass 2: audit uniforms (dedupe shared headers across groups)
  const findings: UniformFinding[] = [];
  const seen = new Set<string>();
  let uniformTotal = 0;
  let sourceUniforms = 0;
  let hiddenUniforms = 0;
  const strippedCache = new Map<string, string>();
  const stripped = (f: string): string => {
    let t = strippedCache.get(f);
    if (t === undefined) {
      t = stripComments(readFileText(f));
      strippedCache.set(f, t);
    }
    return t;
  };
  for (const [groupName, files] of groupModules) {
    // TU-mates per header: direct includers PLUS every sibling header in each
    // includer's transitive include closure (round-6 liveness fix).
    const tuMates = buildTuMates(
      files.map((f) => path.resolve(f)),
      new Set((groupIncludes.get(groupName) ?? []).map((p) => path.resolve(p))),
      readFileText,
    );
    for (const f of files) {
      const mod = modules.get(f);
      if (!mod) continue;
      uniformTotal += mod.uniforms.length;
      sourceUniforms += mod.uniforms.filter((u) => u.hasSource).length;
      hiddenUniforms += mod.uniforms.filter((u) => (u.annotations['hidden'] ?? '').toLowerCase() === 'true').length;
      const mateSet = tuMates.get(path.resolve(f));
      const externFiles = mateSet
        ? [...mateSet]
        : [...(headerIncluders.get(path.resolve(f)) ?? [])];
      const externTexts = externFiles.map(stripped);
      const rel = path.relative(cfg.codebaseRoot, f);
      const modFindings = auditModuleUniforms(groupName, rel, mod, expandUniformUiMacros(stripped(f)), externTexts);
      for (const fd of modFindings) {
        const key = `${rel}|${fd.line}|${fd.name}|${fd.kind}`;
        if (seen.has(key)) continue;
        seen.add(key);
        findings.push(fd);
      }
    }
  }

  // --- emit (sorted for determinism)
  const order: Record<FindingKind, number> = {
    'missing-tooltip': 0,
    'missing-ui-min': 1, 'missing-ui-max': 2,
    'missing-ui-min-required': 3, 'missing-ui-max-required': 4,
    'items-required-missing': 5, 'items-empty-entry': 6, 'items-comma-separated': 7, 'items-non-combo': 8,
    'unused': 9, 'doc-uniform': 10, 'macro-generated-name': 11,
  };
  findings.sort((a, b) => order[a.kind] - order[b.kind] || a.group.localeCompare(b.group) || a.file.localeCompare(b.file) || a.line - b.line || a.name.localeCompare(b.name));

  console.log(`== audit-ui-annotations ==`);
  console.log(`groups scanned: ${groups.length}${exceptGroups.size ? ` (excluded: ${[...exceptGroups].sort().join(', ')})` : ''}`);
  console.log(`uniforms parsed: ${uniformTotal} (source-bound: ${sourceUniforms}, hidden: ${hiddenUniforms}, user-facing: ${uniformTotal - sourceUniforms - hiddenUniforms})`);
  const byKind = new Map<FindingKind, UniformFinding[]>();
  for (const f of findings) {
    const arr = byKind.get(f.kind) ?? [];
    arr.push(f);
    byKind.set(f.kind, arr);
  }
  let declinedCount = 0;
  for (const kind of Object.keys(order) as FindingKind[]) {
    const list = byKind.get(kind) ?? [];
    console.log(`\n-- ${kind}: ${list.length}`);
    for (const f of list) {
      const decline = matchDecline(f);
      if (decline) {
        declinedCount++;
        console.log(`   [${f.group}] ${f.file}:${f.line} ${f.type} ${f.name} — DECLINED: ${decline.reason}`);
      } else {
        console.log(`   [${f.group}] ${f.file}:${f.line} ${f.type} ${f.name} — ${f.detail}`);
      }
    }
  }
  const live = findings.length - declinedCount;
  console.log(`\nsummary: ${live} finding(s) across ${byKind.size} kind(s) (${declinedCount} documented decline(s) excluded from count)`);
  return 0;
}

// ------------------------------------------------------------------- driver --
// Guard: only run when executed directly. Importing this module (e.g. from a
// test or another audit) must NOT trigger the tree run nor process.exit().
if (import.meta.main) {
  const parsedArgs = parseArgs();
  if (parsedArgs.selfTest) {
    const r = runSelfTest();
    console.log(`self-test: ${r.total} assertions, ${r.failed.length} failed`);
    for (const f of r.failed) console.log(`  FAIL: ${f}`);
    process.exit(r.pass ? 0 : 1);
  } else {
    process.exit(main(parsedArgs));
  }
}
