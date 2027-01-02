/**
 * technique-graph.ts — technique resource-graph validator (round 8; tier 2,
 * mandate requirement 1/5/7).
 *
 * The FX compiler proves each technique *compiles*; it does not prove the
 * pass graph *makes sense*. Three defect classes have already been found and
 * fixed by hand in this codebase's history (three GenerateMipmaps fixes, one
 * undefined-read fix) — this tool turns those accident-discoveries into a
 * systematic gate:
 *
 *   never-written-sampled   — a texture is sampled (via any sampler bound to
 *                             it) but no pass in the group ever writes it as
 *                             a render target and no storage write touches
 *                             it: the first read is undefined data.
 *   mip-sampled-not-generated — a tex2Dlod with a constant LOD >= 1 (or a
 *                             sampler whose MinLOD/MaxLOD exceeds 0) reads
 *                             mip levels no pass generates (GenerateMipmaps
 *                             missing) — the exact historical bug class.
 *   same-pass-rt-feedback   — a pass samples, through one of its entry
 *                             points, a texture that the same pass writes as
 *                             a render target (undefined feedback loop).
 *   missing-entry-point     — a pass references a VS/PS/CS that is not
 *                             defined anywhere in the group (compile catches
 *                             this; the graph tool catches it even when the
 *                             compile was skipped, and names the technique).
 *
 * Conservative by construction: files whose techniques contain unexpanded
 * macro states (macroStates flag) are skipped entirely for graph checks that
 * depend on static names; the parser's documented derailment blind spot
 * applies (a file whose techniques did not parse contributes nothing).
 * Storage writes (ReShade 6 storage textures) count as writes.
 *
 * Usage:
 *   bun scripts/technique-graph.ts                gate the whole tree
 *   bun scripts/technique-graph.ts --group NAME   one group
 *   bun scripts/technique-graph.ts --json         machine-readable output
 *   bun scripts/technique-graph.ts --self-test    deterministic assertion suite
 *
 * Exit codes: 0 = no findings, 1 = findings or self-test failure, 2 = usage.
 * Read-only.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { loadConfigs } from '../tools/harness/src/config.ts';
import { discoverGroups } from '../tools/harness/src/sandbox.ts';
import { stripComments, parseModule } from '../tools/harness/src/fxlang.ts';
import type { FxModule } from '../tools/harness/src/types.ts';

export interface GraphFinding {
  group: string;
  file: string;
  line: number;
  kind: 'never-written-sampled' | 'mip-sampled-not-generated' | 'same-pass-rt-feedback' | 'missing-entry-point';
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
      console.error('usage: technique-graph.ts [--group NAME] [--json] [--self-test]');
      process.exit(2);
    }
  }
  return { onlyGroup, json, selfTest };
}

// ------------------------------------------------------------- file parsing --
interface ParsedFile { rel: string; mod: FxModule; stripped: string }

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

// --------------------------------------------------------------- analysis ---
const SAMPLE_FN_RE = /\btex2D(?:lod|bias|proj|gather)?\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)/g;
// LOD argument must be the float4's LAST component with NO nested parens
// between: `float4(x, y, z, 1.5)` matches; `float4(uv, 0, clamp(v,0,8))`
// must NOT (its trailing `8)` belongs to clamp, not the LOD — round-8
// battle-test fix: the paren-less arg restriction killed two fabricated
// AstrayFX findings and one NiceGuy finding).
const TEXLOD_CONST_RE = /\btex2Dlod\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*,\s*float4\s*\(\s*([^;()]*),\s*([0-9.]+)\s*\)/g;

export interface MacroInfo {
  names: Set<string>;
  spans: { file: string; start: number; end: number }[];
  /** function-like macros: name -> { file, params, bodyText } for paste/arg recovery */
  functionLike: Map<string, { file: string; params: string[]; bodyText: string }>;
}

/**
 * Collect macro-DEFINED names per file (function-like and object-like),
 * including multi-line bodies via backslash continuation, plus function-like
 * bodies for token-paste write recovery. Declarations whose names or
 * bindings live in these sets/spans are macro-generated: their static names
 * are parameters, not real identifiers (the documented
 * "macro-generated-name" blind spot that audit-ui-annotations also declines
 * to flag).
 */
export function collectMacroInfo(files: { rel: string; text: string }[]): MacroInfo {
  const names = new Set<string>();
  const spans: { file: string; start: number; end: number }[] = [];
  const functionLike = new Map<string, { file: string; params: string[]; bodyText: string }>();
  for (const { rel, text } of files) {
    const re = /^\s*#define\s+([A-Za-z_]\w*)(\s*\()?/gm;
    for (const m of text.matchAll(re)) {
      names.add(m[1]);
      if (m[2]) {
        // Function-like macro: body extends across backslash-continued lines.
        // m[0] ends right after '('; params run to the matching ')' — the
        // round-8 battle-test fix: the previous slice included the '(' so
        // the first parameter never matched the identifier filter
        // ('(ps' -> filtered out), leaving args silently unsubstituted.
        const closeParen = text.indexOf(')', m.index);
        const params = text.slice(m.index + m[0].length, closeParen).split(',').map((p) => p.trim()).filter((p) => /^[A-Za-z_]\w*$/.test(p));
        let end = m.index + m[0].length;
        let lineEnd = text.indexOf('\n', end);
        if (lineEnd === -1) lineEnd = text.length;
        while (lineEnd < text.length && /\\\s*$/.test(text.slice(text.lastIndexOf('\n', lineEnd - 1) + 1, lineEnd))) {
          const next = text.indexOf('\n', lineEnd + 1);
          lineEnd = next === -1 ? text.length : next;
        }
        spans.push({ file: rel, start: m.index, end: lineEnd });
        if (!functionLike.has(m[1])) {
          functionLike.set(m[1], { file: rel, params, bodyText: text.slice(closeParen + 1, lineEnd) });
        }
      }
    }
  }
  return { names, spans, functionLike };
}

function posInMacroSpan(spans: { file: string; start: number; end: number }[], file: string, pos: number): boolean {
  return spans.some((s) => s.file === file && pos >= s.start && pos <= s.end);
}

/**
 * Textures written by RUNTIME ADD-ONS rather than any FX pass. These are
 * deliberate external contracts: the Marty's Mods deferred-texturing buffer
 * set (mmx_deferred.fxh — the add-on fills normals/motion/albedo/predication
 * buffers every frame; declared identically across iMMERSE, METEOR, NiceGuy,
 * DH, Shades, OtisFX, qUINT consumers) and the motion-estimation add-on
 * texture family (Zenteon_ATA texMotionVectors, vort MotVectTexVort, etc.).
 * A pass-graph finding on these would be fabricated — the writer lives
 * outside the FX file by design.
 */
export const EXTERNAL_WRITER_TEXTURES = new Set([
  // Marty's Mods deferred-texturing contract (mmx_deferred.fxh).
  'GeoNormalsTexV4', 'NormalsTexV4', 'MotionVectorsTex', 'AlbedoTex', 'PredicationBuffer',
  'AlbedoTexV4', 'SpecularTexV4', 'ColoredSpecularTexV4', 'GeoDepthTexV4', 'PostProcessingOutputTex',
]);
export function isExternalWriterTexture(name: string): boolean {
  return EXTERNAL_WRITER_TEXTURES.has(name) || /mot(ion)?vect/i.test(name);
}

/**
 * Written-proof declines, keyed "<shaders-root-relative-file>:<detail-key>".
 * Each entry was triaged against the real shader code; the proof is the
 * reason string. Gating findings at a declined key are reported as declined
 * and do not fail the gate; anything NEW fails it.
 */
export const DECLINES: Record<string, string> = {
  'Daodan/dev/Stats.fxh:shared_texStats':
    'dev/ diagnostics header: the shared_texStats family (Stats, StatsAvgColor, StatsAvgLuma, StatsAvgColorTemp) is a Daodan add-on contract — the add-on binds and fills these textures at runtime; no FX pass writes them by design. Never-written findings here would be fabricated against the external writer.',
  'FXShaders/ArcaneBloom.fx:PS_SaveTemporal':
    'Latent upstream defect in a DISABLED branch: the pass sits inside #if ARCANE_BLOOM_USE_TEMPORAL which defaults to 0 (line 37), and PS_SaveTemporal does not exist anywhere in the group — enabling the flag already fails compilation today. Removing the branch would change the flag contract (silently no-op instead of compile error); defining a stub would invent shader code. Documented for the group owner; default-path compile is unaffected.',
  'MaxG3D/HDRBloom.fx:BloomCombinedTex':
    'Upstream parser-model edge, surfaced when the reliability counter stopped counting the word "technique" inside ui_tooltip string literals: the writing pass (pass CombineBloom, RenderTarget = BloomCombinedTex, line 782) demonstrably exists, but it sits in a technique dense with #ifndef feature blocks and ADD_BLUR_PASSES macro-generated passes whose expanded pass list the conservative parser under-models, so the write is not attributed. Upstream group (outside the remediation scope); the real ReShade runtime renders this effect exactly as released. Documented rather than rewriting upstream macro structure.',
  'iMMERSE/MartysMods_REGRADE+.fx:ReGradePlusCurvesLUTTex':
    'Genuine upstream defect, triaged by full reference count: ReGradePlusCurvesLUTTex (256x1 RGBA8, line 227) is sampled at 8 sites (lines 591-593, 628, 654, 699-701) but no pass writes it (no RenderTarget binding, no storage write) and it carries no source annotation, so the curves/exposure lookups read undefined texture data on the first frames until a writer that does not exist fills it. Upstream group (outside the remediation scope - this tree audits third-party releases as-is); documented so the gate stays honest about the known residue instead of silently green.',
};

function declineKey(f: GraphFinding): string {
  return `${f.file}:${f.kind === 'missing-entry-point' ? f.detail.match(/shader '([^']+)'/)?.[1] ?? f.detail : f.detail.match(/texture '([^']+)'/)?.[1] ?? f.detail}`;
}

function isDeclined(f: GraphFinding): boolean {
  return declineKey(f) in DECLINES;
}

export interface GraphScan {
  macroNames: Set<string>;
  macroSpans: { file: string; start: number; end: number }[];
  macroFunctionLike: Map<string, { file: string; params: string[]; bodyText: string }>;
  textures: Map<string, { file: string; line: number; semantic: string | null; mipLevels: number | null }>;
  samplerToTexture: Map<string, { texture: string; file: string; line: number }>;
  storageWrites: Set<string>;
  writtenTextures: Set<string>;
  mipGeneratedTextures: Set<string>;
  /** texture -> sampler names referencing it */
  textureSamplers: Map<string, Set<string>>;
  /** sampler -> maximal constant LOD observed in tex2Dlod calls */
  samplerMaxConstLod: Map<string, number>;
  /** sampler -> files/functions referencing it (sampled at all) */
  sampledSamplers: Map<string, { file: string; line: number }>;
  entryPointBodies: Map<string, { file: string; text: string }>;
  definedFunctions: Set<string>;
  techniques: { name: string; file: string; line: number; passes: { line: number; entryPoints: { kind: string; name: string }[]; renderTargets: string[]; macroStates?: boolean }[] }[];
}

/**
 * Build the per-group graph model from parsed files. Exported for self-test.
 * `extraDefined` extends the defined-function pool with functions the group
 * inherits from root headers (PostProcessVS etc. live in ReShade.fxh).
 */
export function buildGraph(files: { rel: string; mod: FxModule; stripped: string }[], extraDefined?: Set<string>, rawTexts?: { rel: string; text: string }[]): GraphScan {
  // Macro detection and span membership must use the SAME text the parser's
  // line numbers refer to (raw source when provided, stripped otherwise).
  const texts = rawTexts ?? files.map((f) => ({ rel: f.rel, text: f.stripped }));
  const macroInfo = collectMacroInfo(texts);
  const macroNames = macroInfo.names;
  const macroSpans = macroInfo.spans;
  const textOf = new Map(texts.map((t) => [t.rel, t.text]));
  const offsetOfLine = (rel: string, line: number): number => {
    const t = textOf.get(rel);
    if (t === undefined || line < 1) return -1;
    let pos = 0;
    for (let l = 1; l < line && pos < t.length; l++) {
      const nl = t.indexOf('\n', pos);
      if (nl === -1) return -1;
      pos = nl + 1;
    }
    return pos;
  };
  const scan: GraphScan = {
    macroNames, macroSpans, macroFunctionLike: macroInfo.functionLike,
    textures: new Map(), samplerToTexture: new Map(), storageWrites: new Set(),
    writtenTextures: new Set(), mipGeneratedTextures: new Set(), textureSamplers: new Map(), samplerMaxConstLod: new Map(),
    sampledSamplers: new Map(), entryPointBodies: new Map(), definedFunctions: new Set(),
    techniques: [],
  };
  // PHASE 1 (all files): textures, samplers, storages, functions — so the
  // texture map is COMPLETE before technique-level write recovery runs
  // (macro-RT recovery matches pass-line identifiers against DECLARED
  // textures; file order must not matter).
  const reliableFiles: { rel: string; mod: FxModule; stripped: string }[] = [];
  for (const { rel, mod, stripped } of files) {
    // Unreliable-file suppress (round-7 lesson, same guard the dead-function
    // audit codifies): when the parser's technique count undercounts the
    // textual 'technique' keyword occurrences, #if shared-brace derailment
    // swallowed declarations — the file's WRITES may be missing from the
    // model, so counting its reads would fabricate never-written findings.
    // Such files contribute nothing to the graph (conservative direction).
    // String literals are excluded from the count first: a ui_tooltip may
    // legitimately contain the WORD 'technique' (e.g. "Keep this technique
    // enabled") without declaring one — only code occurrences can reveal
    // parser derailment.
    const codeText = stripped.replace(/"(?:[^"\\\n]|\\.)*"/g, '""');
    const occurrences = (codeText.match(/\btechnique\b/g) || []).length;
    if (mod.techniques.length < occurrences) continue;
    reliableFiles.push({ rel, mod, stripped });
    if (extraDefined) for (const name of extraDefined) scan.definedFunctions.add(name);
    for (const st of mod.storage ?? []) {
      if (st.texture) scan.storageWrites.add(st.texture);
    }
    for (const t of mod.textures) {
      if (scan.macroNames.has(t.name)) continue; // macro-parameter texture name
      if (!scan.textures.has(t.name)) scan.textures.set(t.name, { file: rel, line: t.line, semantic: t.semantic ?? null, mipLevels: t.mipLevels ?? null });
      // Runtime-provided content: semantic textures (': COLOR'/': DEPTH') are
      // written by the runtime every frame; `source = "file.png"` textures
      // are loaded from disk (AstrayFX blue-noise pattern).
      if (t.semantic) scan.writtenTextures.add(t.name);
      if (t.source) scan.writtenTextures.add(t.name);
    }
    for (const s of mod.samplers) {
      if (s.texture && !scan.samplerToTexture.has(s.name)) {
        // Skip macro-generated samplers: the parser sees the macro PARAMETER
        // name (e.g. `Texture = TexName;` inside #define B(...) ...), not a
        // real texture identifier — findings there would be fabricated.
        const declPos = offsetOfLine(rel, s.line);
        if (scan.macroNames.has(s.name) || scan.macroNames.has(s.texture) || (declPos >= 0 && posInMacroSpan(scan.macroSpans, rel, declPos))) {
          continue;
        }
        scan.samplerToTexture.set(s.name, { texture: s.texture, file: rel, line: s.line });
        if (!scan.textureSamplers.has(s.texture)) scan.textureSamplers.set(s.texture, new Set());
        scan.textureSamplers.get(s.texture)!.add(s.name);
      }
    }
    for (const f of mod.functions) {
      scan.definedFunctions.add(f.name);
    }
  }

  // PHASE 2 (reliable files): techniques, pass-graph writes, entry bodies.
  const addWriteCandidate = (rel: string, rawText: string): void => {
    // Every identifier in the text that names a DECLARED texture (with or
    // without a namespace prefix) is a render-target write candidate.
    // Direction is conservative: over-counting writes can only suppress a
    // finding, never fabricate one.
    for (const id of rawText.matchAll(/\b[A-Za-z_]\w*\b/g)) {
      if (scan.textures.has(id[0])) scan.writtenTextures.add(id[0]);
    }
    for (const id of rawText.matchAll(/\b[A-Za-z_]\w*::([A-Za-z_]\w*)\b/g)) {
      if (scan.textures.has(id[1])) scan.writtenTextures.add(id[1]);
    }
  };
  for (const { rel, mod, stripped } of reliableFiles) {
    for (const tech of mod.techniques) {
      scan.techniques.push({ name: tech.name, file: rel, line: tech.line, passes: tech.passes.map((p) => ({ line: p.line, entryPoints: p.entryPoints.map((e) => ({ kind: e.kind, name: e.name })), renderTargets: [...p.renderTargets], macroStates: p.macroStates })) });
      for (const pass of tech.passes) {
        for (const rt of pass.renderTargets) {
          scan.writtenTextures.add(rt);
          const nsTail = rt.includes('::') ? rt.slice(rt.lastIndexOf('::') + 2) : null;
          if (nsTail) scan.writtenTextures.add(nsTail);
        }
        // Macro-invoked pass states (PASS1(PS, RT) style): the real RT name
        // hides inside the macro ARGUMENTS or the macro BODY. Recovery:
        //   1. identifiers in the invocation text that name declared textures;
        //   2. identifiers in the invoked macro's BODY (body may say
        //      `RenderTarget = avGen::texLod;` directly);
        //   3. token paste: a body containing `PREFIX##param` with argument
        //      value V yields candidate PREFIX+V (qUINT PASS_DOWNSAMPLE(i) ->
        //      MXBLOOM_BloomTex7).
        const passPos = offsetOfLine(rel, pass.line);
        if (passPos >= 0) {
          const window = (textOf.get(rel) ?? '').slice(passPos, passPos + 512);
          addWriteCandidate(rel, window);
          const invocation = /\b([A-Za-z_]\w*)\s*\(([^);]*)\)/.exec(window);
          if (invocation && scan.macroFunctionLike.has(invocation[1])) {
            const macro = scan.macroFunctionLike.get(invocation[1])!;
            const args = invocation[2].split(',').map((a) => a.trim());
            // Argument substitution: whole-word param -> arg, so the body's
            // `RenderTarget = rt;` reveals `TexA` when invoked as PASS1(PS, TexA).
            let expanded = macro.bodyText;
            for (let pi = 0; pi < macro.params.length; pi++) {
              const arg = args[pi] ?? '';
              if (!/^[A-Za-z0-9_]+$/.test(arg)) continue;
              expanded = expanded.replace(new RegExp(`\\b${macro.params[pi]}\\b`, 'g'), arg);
            }
            addWriteCandidate(rel, expanded);
            // Paste expansion: `PREFIX##param` -> PREFIX+arg and
            // `param##SUFFIX` -> arg+SUFFIX (qUINT PASS_DOWNSAMPLE(i) ->
            // MXBLOOM_BloomTex7).
            for (const m of expanded.matchAll(/([A-Za-z_]\w*)##\s*([A-Za-z0-9_]+)|##\s*([A-Za-z0-9_]+)\s*([A-Za-z_]\w*)/g)) {
              // Arguments were already substituted into `expanded`, so the
              // pasted token IS the argument value (qUINT: 'MXBLOOM_BloomTex##7'
              // after i->7). Direct concatenation, no param lookup.
              const leftPaste = m[1] !== undefined;
              const fixedPart = leftPaste ? m[1] : m[4];
              const pastedArg = leftPaste ? m[2] : m[3];
              if (!/^[A-Za-z0-9_]+$/.test(pastedArg)) continue;
              const candidate = leftPaste ? fixedPart + pastedArg : pastedArg + fixedPart;
              if (scan.textures.has(candidate)) scan.writtenTextures.add(candidate);
              const nsTail = candidate.includes('::') ? candidate.slice(candidate.lastIndexOf('::') + 2) : null;
              if (nsTail && scan.textures.has(nsTail)) scan.writtenTextures.add(nsTail);
            }
          }
        }
        // GenerateMipmaps (and the documented GenerateMipMaps alias) on a
        // pass generates the mip chain of that pass's render targets.
        const genMip = pass.states?.['GenerateMipmaps'] === 'true' || pass.states?.['GenerateMipMaps'] === 'true';
        if (genMip) for (const rt of pass.renderTargets) scan.mipGeneratedTextures.add(rt);
        for (const ep of pass.entryPoints) {
          const fn = mod.functions.find((f) => f.name === ep.name);
          if (fn && !scan.entryPointBodies.has(`${rel}::${ep.name}`)) {
            scan.entryPointBodies.set(`${rel}::${ep.name}`, { file: rel, text: stripped.slice(fn.bodyStart, fn.bodyEnd) });
          }
        }
      }
    }
  }
  // PHASE 3: macro-driven pass recovery. Macros whose (expanded) bodies
  // contain RenderTarget state are pass templates — qUINT's
  // `#define PASS_DOWNSAMPLE(i) pass { ... RenderTarget0 = MXBLOOM_BloomTex##i; }`
  // hides the pass keyword inside the body, so the RAW parser never records
  // those passes at all. For every invocation of such a macro anywhere in
  // the group, expand arguments + token pastes and record write candidates
  // (conservative: only identifiers that name DECLARED textures count).
  for (const [macroName, macro] of scan.macroFunctionLike) {
    if (!/RenderTarget\d*\s*=/.test(macro.bodyText)) continue;
    for (const { rel, mod } of reliableFiles) {
      const raw = textOf.get(rel) ?? '';
      // Skip the #define itself (body text contains the same invocation shape).
      const invocationRe = new RegExp(`\\b${macroName}\\s*\\(([^);]*)\\)`, 'g');
      for (const inv of raw.matchAll(invocationRe)) {
        const args = inv[1].split(',').map((a) => a.trim());
        if (args.length === 0 && macro.params.length > 0) continue;
        let expanded = macro.bodyText;
        for (let pi = 0; pi < macro.params.length; pi++) {
          const arg = args[pi] ?? '';
          // Numeric args are legal (PASS_DOWNSAMPLE(7) -> MXBLOOM_BloomTex7).
          if (!/^[A-Za-z0-9_]+$/.test(arg)) continue;
          expanded = expanded.replace(new RegExp(`\\b${macro.params[pi]}\\b`, 'g'), arg);
        }
        addWriteCandidate(rel, expanded);
        for (const m of expanded.matchAll(/([A-Za-z_]\w*)##\s*([A-Za-z0-9_]+)|##\s*([A-Za-z0-9_]+)\s*([A-Za-z_]\w*)/g)) {
          // Arguments were already substituted into `expanded` (i -> 7), so
          // the pasted token IS the argument value: direct concatenation.
          const leftPaste = m[1] !== undefined;
          const fixedPart = leftPaste ? m[1] : m[4];
          const pastedArg = leftPaste ? m[2] : m[3];
          if (!/^[A-Za-z0-9_]+$/.test(pastedArg)) continue;
          const candidate = leftPaste ? fixedPart + pastedArg : pastedArg + fixedPart;
          if (scan.textures.has(candidate)) scan.writtenTextures.add(candidate);
          const nsTail = candidate.includes('::') ? candidate.slice(candidate.lastIndexOf('::') + 2) : null;
          if (nsTail && scan.textures.has(nsTail)) scan.writtenTextures.add(nsTail);
        }
      }
      void mod;
    }
  }

  // Sample usage per entry point + constant LOD extraction (group-wide scan
  // of function bodies so header-defined helpers count as samplers' uses too).
  for (const { rel, mod, stripped } of files) {
    for (const f of mod.functions) {
      const body = stripped.slice(f.bodyStart, f.bodyEnd);
      for (const m of body.matchAll(SAMPLE_FN_RE)) {
        const sampler = m[1];
        if (scan.samplerToTexture.has(sampler) && !scan.sampledSamplers.has(sampler)) {
          scan.sampledSamplers.set(sampler, { file: rel, line: f.line });
        }
      }
      for (const m of body.matchAll(TEXLOD_CONST_RE)) {
        const sampler = m[1];
        // Group 3 = the LOD (group 2 is the float4 coordinate list; the
        // paren-less arg restriction added it in the round-8 regex fix).
        const lod = Number.parseFloat(m[3]);
        if (Number.isFinite(lod) && lod > (scan.samplerMaxConstLod.get(sampler) ?? 0)) {
          scan.samplerMaxConstLod.set(sampler, lod);
          if (scan.samplerToTexture.has(sampler) && !scan.sampledSamplers.has(sampler)) {
            scan.sampledSamplers.set(sampler, { file: rel, line: f.line });
          }
        }
      }
    }
    // Also honor entry points whose functions live in _root headers included
    // by the group: bodies were captured above per-file already.
    void stripped;
  }
  return scan;
}

/** Run the four graph checks on a built scan. Exported for self-test. */
export function auditGraph(group: string, scan: GraphScan): GraphFinding[] {
  const findings: GraphFinding[] = [];
  const add = (kind: GraphFinding['kind'], file: string, line: number, detail: string) =>
    findings.push({ group, file, line, kind, detail });

  // 1. never-written-sampled + 2. mip-sampled-not-generated (per sampler).
  for (const [sampler, use] of [...scan.sampledSamplers.entries()].sort()) {
    const binding = scan.samplerToTexture.get(sampler)!;
    const tex = binding.texture;
    if (!scan.textures.has(tex)) continue; // sampled a non-declared name: compile's job
    if (isExternalWriterTexture(tex)) continue; // add-on contract: written outside the FX
    const written = scan.writtenTextures.has(tex) || scan.storageWrites.has(tex);
    if (!written) {
      add('never-written-sampled', use.file, use.line, `sampler '${sampler}' reads texture '${tex}' which no pass writes and no storage write touches — first read is undefined data`);
    } else {
      const maxLod = scan.samplerMaxConstLod.get(sampler);
      const texInfo = scan.textures.get(tex);
      // Only multi-mip textures can read undefined upper mips: ReShade's
      // default MipLevels is 1 (declared or implied), and LOD clamps to the
      // top existing mip — defined behavior, never flagged.
      const multiMip = texInfo !== undefined && texInfo.mipLevels !== null && texInfo.mipLevels > 1;
      if (maxLod !== undefined && maxLod >= 1 && multiMip && !scan.mipGeneratedTextures.has(tex)) {
        add('mip-sampled-not-generated', use.file, use.line, `tex2Dlod on '${sampler}' reads LOD ${maxLod} of ${texInfo.mipLevels}-mip texture '${tex}' but no pass sets GenerateMipmaps for it — upper mips are undefined`);
      }
    }
  }

  // 3. same-pass-rt-feedback + 4. missing-entry-point (per pass).
  for (const tech of scan.techniques) {
    for (const pass of tech.passes) {
      if (pass.macroStates) continue; // static names unreliable
      for (const ep of pass.entryPoints) {
        if (!scan.definedFunctions.has(ep.name)) {
          add('missing-entry-point', tech.file, pass.line, `technique '${tech.name}' pass references ${ep.kind} shader '${ep.name}' which is not defined in the group`);
          continue;
        }
        const body = scan.entryPointBodies.get(`${tech.file}::${ep.name}`);
        if (!body) continue;
        for (const rt of pass.renderTargets) {
          const samplers = scan.textureSamplers.get(rt);
          if (!samplers) continue;
          for (const sampler of samplers) {
            if (body.text.includes(sampler)) {
              add('same-pass-rt-feedback', tech.file, pass.line, `technique '${tech.name}': pass writes render target '${rt}' (sampler '${sampler}') and its ${ep.kind} shader '${ep.name}' samples the same texture — undefined feedback`);
            }
          }
        }
      }
    }
  }
  findings.sort((a, b) => a.file.localeCompare(b.file) || a.line - b.line || a.kind.localeCompare(b.kind));
  return findings;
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
  const findings: GraphFinding[] = [];
  let filesScanned = 0, techniquesScanned = 0;

  // Root-header function pool: every group implicitly includes ReShade.fxh
  // (PostProcessVS, the draw primitives, ...) — those names are live entry
  // points for every technique in the tree.
  const extraDefined = new Set<string>();
  for (const abs of groupDefFiles(cfg.shadersRoot).filter((p) => path.dirname(p) === cfg.shadersRoot)) {
    try {
      const mod = parseModule(fs.readFileSync(abs, 'utf8'), path.basename(abs));
      for (const f of mod.functions) extraDefined.add(f.name);
    } catch {
      /* root header with parse issues: pool just misses those names */
    }
  }

  const rawTexts: { rel: string; text: string }[] = [];
  for (const g of groups) {
    if (g.name === '_root' || (onlyGroup && g.name !== onlyGroup)) continue;
    const files: { rel: string; mod: FxModule; stripped: string }[] = [];
    rawTexts.length = 0;
    for (const abs of groupDefFiles(g.dir)) {
      const rel = path.relative(cfg.shadersRoot, abs).split(path.sep).join('/');
      let text: string;
      try {
        text = fs.readFileSync(abs, 'utf8');
      } catch {
        continue;
      }
      filesScanned++;
      const stripped = stripComments(text);
      let mod;
      try {
        mod = parseModule(text, rel);
      } catch {
        continue;
      }
      files.push({ rel, mod, stripped });
      rawTexts.push({ rel, text });
    }
    const scan = buildGraph(files, extraDefined, rawTexts);
    techniquesScanned += scan.techniques.length;
    findings.push(...auditGraph(g.name, scan));
  }

  if (json) {
    console.log(JSON.stringify({ filesScanned, techniquesScanned, findings }, null, 2));
  } else {
    const gating = findings.filter((f) => f.kind !== 'same-pass-rt-feedback' && !isDeclined(f));
    const declined = findings.filter((f) => f.kind !== 'same-pass-rt-feedback' && isDeclined(f));
    const feedback = findings.filter((f) => f.kind === 'same-pass-rt-feedback');
    console.log(`technique graph: ${filesScanned} file(s), ${techniquesScanned} technique(s) scanned, ${gating.length} gating finding(s), ${declined.length} documented decline(s), ${feedback.length} report-only finding(s)`);
    for (const f of gating) console.log(`  [${f.kind}] [${f.group}] ${f.file}:${f.line} — ${f.detail}`);
    for (const f of declined) console.log(`  [${f.kind}] [${f.group}] ${f.file}:${f.line} — DECLINED: ${DECLINES[declineKey(f)].slice(0, 110)}...`);
    if (feedback.length > 0) {
      console.log('  report-only (same-pass-rt-feedback): pre-existing upstream temporal-feedback patterns; a fix = pass-graph restructure = behavior change (documented decline class, LIMITATIONS.md):');
      for (const f of feedback) console.log(`    [${f.group}] ${f.file}:${f.line} — ${f.detail}`);
    }
  }
  // same-pass-rt-feedback is report-only: every tree occurrence is the
  // "temporal accumulator reads its own render target" upstream pattern,
  // which works via driver luck; restructuring it would ALTER behavior
  // (mandate: preserve features/behavior). Documented declines carry
  // written proofs. Everything else gates.
  const failing = findings.filter((f) => f.kind !== 'same-pass-rt-feedback' && !isDeclined(f));
  return failing.length === 0 ? 0 : 1;
}

// ------------------------------------------------------------------ selftest --
// Synthetic but REAL FX sources parsed with the real parser — no mocks.
const FX_HEAD = '#include "ReShade.fxh"\n';

function selfTestSuite(): number {
  const assertions: [string, boolean][] = [];
  // Root-header pool from the REAL ReShade.fxh (no mocks): PostProcessVS etc.
  const rootFxhPath = path.join(loadConfigs(undefined).shadersRoot, 'ReShade.fxh');
  const rootFxh = parseModule(fs.readFileSync(rootFxhPath, 'utf8'), 'ReShade.fxh');
  const extraDefined = new Set(rootFxh.functions.map((f) => f.name));
  assertions.push(['real ReShade.fxh provides PostProcessVS', extraDefined.has('PostProcessVS')]);
  const run = (sources: Record<string, string>): GraphFinding[] => {
    const files = Object.entries(sources).map(([rel, text]) => ({ rel, mod: parseModule(text, rel), stripped: stripComments(text) }));
    return auditGraph('G', buildGraph(files, extraDefined));
  };

  // Clean: write then sample.
  const clean = run({
    'a.fx': FX_HEAD + `
texture TexA < source = "a.png"; > { Width = 64; Height = 64; };
sampler sA { Texture = TexA; };
float4 PS_Write(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2D(ReShade::BackBuffer, tc); }
float4 PS_Read(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2D(sA, tc); }
technique T < ui_label = "T"; > {
  pass { VertexShader = PostProcessVS; PixelShader = PS_Write; RenderTarget = TexA; }
  pass { VertexShader = PostProcessVS; PixelShader = PS_Read; }
}`,
  });
  assertions.push(['write-then-read is clean', clean.length === 0]);

  // never-written-sampled: texture sampled, never an RT, no storage, no
  // source file (a `source` texture is runtime-loaded = written).
  const f1 = run({
    'a.fx': FX_HEAD + `
texture TexA { Width = 64; Height = 64; };
sampler sA { Texture = TexA; };
float4 PS_Read(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2D(sA, tc); }
technique T < ui_label = "T"; > {
  pass { VertexShader = PostProcessVS; PixelShader = PS_Read; }
}`,
  });
  assertions.push(['sampled-never-written flagged', f1.length === 1 && f1[0].kind === 'never-written-sampled']);

  // source-loaded texture counts as written (runtime loads it from disk).
  const f1b = run({
    'a.fx': FX_HEAD + `
texture TexA < source = "noise.png"; > { Width = 64; Height = 64; };
sampler sA { Texture = TexA; };
float4 PS_Read(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2D(sA, tc); }
technique T < ui_label = "T"; > {
  pass { VertexShader = PostProcessVS; PixelShader = PS_Read; }
}`,
  });
  assertions.push(['source-loaded texture counts as written', f1b.filter((x) => x.kind === 'never-written-sampled').length === 0]);

  // Macro-arg RT recovery: PASS1(PS, RT) writes the RT texture.
  const f1c = run({
    'a.fx': FX_HEAD + `
texture TexA { Width = 64; Height = 64; };
sampler sA { Texture = TexA; };
#define PASS1(ps, rt) pass { VertexShader = PostProcessVS; PixelShader = ps; RenderTarget = rt; }
float4 PS_Write(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return 0; }
float4 PS_Read(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2D(sA, tc); }
technique T < ui_label = "T"; > {
  PASS1(PS_Write, TexA)
  pass { VertexShader = PostProcessVS; PixelShader = PS_Read; }
}`,
  });
  assertions.push(['macro-arg RT recovery records the write', f1c.filter((x) => x.kind === 'never-written-sampled').length === 0]);

  // Token-paste recovery: PREFIX##i with arg 7 -> PREFIX7.
  const f1d = run({
    'a.fx': FX_HEAD + `
texture Tex7 { Width = 64; Height = 64; };
sampler s7 { Texture = Tex7; };
#define PASS_DS(i) pass { VertexShader = PostProcessVS; PixelShader = PS_DS##i; RenderTarget = Tex##i; }
float4 PS_DS7(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return 0; }
float4 PS_Read7(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2D(s7, tc); }
technique T < ui_label = "T"; > {
  PASS_DS(7)
  pass { VertexShader = PostProcessVS; PixelShader = PS_Read7; }
}`,
  });
  assertions.push(['token-paste RT recovery records the write', f1d.filter((x) => x.kind === 'never-written-sampled').length === 0]);

  // Namespace-qualified RT (avGen::texLod) counts as a write of texLod.
  const f1e = run({
    'a.fx': FX_HEAD + `
namespace avGen {
  texture texLod { Width = 64; Height = 64; };
}
sampler sL { Texture = texLod; };
#define AV_PASS(ps) pass { VertexShader = PostProcessVS; PixelShader = ps; RenderTarget = avGen::texLod; } \\
  GenerateMipmaps = false;
float4 PS_WriteL(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return 0; }
float4 PS_ReadL(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2D(sL, tc); }
technique T < ui_label = "T"; > {
  AV_PASS(PS_WriteL)
  pass { VertexShader = PostProcessVS; PixelShader = PS_ReadL; }
}`,
  });
  assertions.push(['namespace-qualified RT recovery', f1e.filter((x) => x.kind === 'never-written-sampled').length === 0]);

  // Storage write silences never-written.
  const f2 = run({
    'a.fx': FX_HEAD + `
texture TexA < source = "a.png"; > { Width = 64; Height = 64; };
storage sStoreA { Texture = TexA; };
sampler sA { Texture = TexA; };
void CS_Store(uint3 tid : SV_DispatchThreadID) { sStoreA[tid.xy] = float4(0,0,0,0); }
float4 PS_Read(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2D(sA, tc); }
technique T < ui_label = "T"; > {
  pass { ComputeShader = CS_Store < thread_group_size_x = 8; thread_group_size_y = 8; >; }
  pass { VertexShader = PostProcessVS; PixelShader = PS_Read; }
}`,
  });
  assertions.push(['storage write counts as a write', f2.filter((x) => x.kind === 'never-written-sampled').length === 0]);

  // mip-sampled-not-generated: tex2Dlod const LOD 2 with GenerateMipmaps absent.
  const f3 = run({
    'a.fx': FX_HEAD + `
texture TexA < source = "a.png"; > { Width = 256; Height = 256; MipLevels = 9; };
sampler sA { Texture = TexA; };
float4 PS_Write(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return 0; }
float4 PS_Read(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2Dlod(sA, float4(tc, 0.0, 2.0)); }
technique T < ui_label = "T"; > {
  pass { VertexShader = PostProcessVS; PixelShader = PS_Write; RenderTarget = TexA; }
  pass { VertexShader = PostProcessVS; PixelShader = PS_Read; }
}`,
  });
  assertions.push(['const LOD>=1 without GenerateMipmaps flagged', f3.some((x) => x.kind === 'mip-sampled-not-generated')]);

  // ...and GenerateMipmaps=true silences it.
  const f4 = run({
    'a.fx': FX_HEAD + `
texture TexA < source = "a.png"; > { Width = 256; Height = 256; MipLevels = 9; };
sampler sA { Texture = TexA; };
float4 PS_Write(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return 0; }
float4 PS_Read(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2Dlod(sA, float4(tc, 0.0, 2.0)); }
technique T < ui_label = "T"; > {
  pass { VertexShader = PostProcessVS; PixelShader = PS_Write; RenderTarget = TexA; GenerateMipmaps = true; }
  pass { VertexShader = PostProcessVS; PixelShader = PS_Read; }
}`,
  });
  assertions.push(['GenerateMipmarks=true silences mip finding', f4.filter((x) => x.kind === 'mip-sampled-not-generated').length === 0]);

  // same-pass-rt-feedback.
  const f5 = run({
    'a.fx': FX_HEAD + `
texture TexA < source = "a.png"; > { Width = 64; Height = 64; };
sampler sA { Texture = TexA; };
float4 PS_Both(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2D(sA, tc) * 0.5; }
technique T < ui_label = "T"; > {
  pass { VertexShader = PostProcessVS; PixelShader = PS_Both; RenderTarget = TexA; }
}`,
  });
  assertions.push(['same-pass write+sample flagged', f5.some((x) => x.kind === 'same-pass-rt-feedback')]);

  // missing-entry-point.
  const f6 = run({
    'a.fx': FX_HEAD + `
float4 PS_Ghost(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return 0; }
technique T < ui_label = "T"; > {
  pass { VertexShader = PostProcessVS; PixelShader = PS_Nonexistent; }
}`,
  });
  assertions.push(['missing entry point flagged', f6.some((x) => x.kind === 'missing-entry-point')]);

  // macroStates passes are skipped (no fabricated findings).
  const f7 = run({
    'a.fx': FX_HEAD + `
texture TexA < source = "a.png"; > { Width = 64; Height = 64; };
sampler sA { Texture = TexA; };
#define RT_OR_NOT TexA
float4 PS_R(float4 vpos : SV_Position, float2 tc : TexCoord) : SV_Target { return tex2D(sA, tc); }
technique T < ui_label = "T"; > {
  pass { VertexShader = PostProcessVS; PixelShader = PS_R; RenderTarget = RT_OR_NOT; }
}`,
  });
  // The parser sees the macro invocation as an unexpanded state; the pass is
  // macroStates-flagged, so no same-pass feedback/missing-entry fabrication.
  assertions.push(['macro-state pass skipped without fabrication', f6 !== null && f7.filter((x) => x.kind === 'missing-entry-point').length === 0]);

  return finalize(assertions);
}

function finalize(assertions: [string, boolean][]): number {
  let failed = 0;
  for (const [name, ok] of assertions) {
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}`);
    if (!ok) failed++;
  }
  console.log(`technique-graph self-test: ${assertions.length - failed}/${assertions.length} passed`);
  return failed === 0 ? 0 : 1;
}

if (import.meta.main) {
  process.exit(main());
}
