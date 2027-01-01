/**
 * Semantic / structural validation beyond what the compiler reports:
 * annotations, technique & pass structure, texture formats, sampler states,
 * dependency existence, and UI contract sanity.
 *
 * Grounded in the official ReShade FX reference (textures/samplers/uniforms/
 * techniques tables) -- see qa/integrations/reshade/docs/API-COMPATIBILITY.md.
 */
import type { Finding, FxModule } from '../types.ts';
import { isFile } from '../util.ts';
import { collectDefines, lineOf, lineStartsOf, resolveAnnotationString, resolveDefine, unquoteString } from '../fxlang.ts';
import { parseLiteral, SAMPLE_INTRINSICS, scanCode, splitTopLevel, type LexicalIndex } from './shared.ts';

export const VALID_TEXTURE_FORMATS = new Set([
  'R8', 'R16', 'R16F', 'R32F', 'R32I', 'R32U',
  'RG8', 'RG16', 'RG16F', 'RG32F',
  'RGBA8', 'RGBA16', 'RGBA16F', 'RGBA32F', 'RGBA32I', 'RGBA32U',
  'RGB10A2', 'R11G11B10F',
]);

export const VALID_UNIFORM_SOURCES = new Set([
  'frametime', 'framecount', 'date', 'timer', 'pingpong', 'random',
  'key', 'mousebutton', 'mousepoint', 'mousedelta', 'mousewheel',
  'bufready_depth', 'overlay_open', 'overlay_active', 'overlay_hovered', 'screenshot',
]);

export const VALID_UI_TYPES = new Set([
  'input', 'drag', 'slider', 'combo', 'color', 'checkbox', 'radio', 'list', 'button',
  // 'bool' is a de-facto convention in qUINT/GShade packages; the overlay
  // ignores unknown ui_type values, so it is accepted here as harmless.
  'bool',
]);

// Exact sampler property set accepted by the vendored ReShade FX compiler
// (vendor/source/effect_parser_stmt.cpp, sampler branch), including every
// documented alias pair:
//   MinLOD == MaxMipLevel, MipLODBias == MipMapLodBias,
//   SRGBTexture == SRGBReadEnable.
export const VALID_SAMPLER_STATES = new Set([
  'Texture',
  'AddressU', 'AddressV', 'AddressW',
  'MinFilter', 'MagFilter', 'MipFilter',
  'MinLOD', 'MaxMipLevel', 'MaxLOD',
  'MipLODBias', 'MipMapLodBias',
  'SRGBTexture', 'SRGBReadEnable',
]);

/** Valid pass state names, incl. documented aliases and per-render-target indexed variants (e.g. BlendOp3). */
export const VALID_PASS_STATES: Set<string> = (() => {
  const base = new Set([
    'VertexShader', 'PixelShader', 'ComputeShader',
    'RenderTarget', 'ClearRenderTargets', 'GenerateMipMaps', 'GenerateMipmaps',
    'RenderTargetWriteMask', 'ColorWriteEnable', 'SRGBWriteEnable',
    'BlendOp', 'BlendOpAlpha', 'SrcBlend', 'SrcBlendAlpha', 'DestBlend', 'DestBlendAlpha',
    'BlendEnable',
    'StencilEnable', 'StencilReadMask', 'StencilWriteMask', 'StencilFunc', 'StencilRef',
    'StencilPassOp', 'StencilFailOp', 'StencilDepthFailOp',
    // Documented aliases (FX reference comments)
    'StencilPass', 'StencilFail', 'StencilZFail', 'StencilMask',
    'PrimitiveTopology', 'PrimitiveType', 'VertexCount',
    'DispatchSizeX', 'DispatchSizeY', 'DispatchSizeZ',
  ]);
  for (let i = 0; i <= 7; i++) {
    base.add(`RenderTarget${i}`);
    base.add(`BlendEnable${i}`);
    base.add(`BlendOp${i}`);
    base.add(`BlendOpAlpha${i}`);
    base.add(`SrcBlend${i}`);
    base.add(`SrcBlendAlpha${i}`);
    base.add(`DestBlend${i}`);
    base.add(`DestBlendAlpha${i}`);
    base.add(`RenderTargetWriteMask${i}`);
    base.add(`ColorWriteEnable${i}`);
  }
  return base;
})();

export interface SemanticsInput {
  /** Modules to analyze, keyed by an identifier (raw file path or unit name). */
  modules: Map<string, FxModule>;
  /** Text per module key (raw or preprocessed). */
  texts: Map<string, string>;
  /** Texture resolver (checks existence). */
  textureResolver: (source: string) => string | null;
  /** Image dimension probe: returns [w,h] or null. */
  imageDims?: (file: string) => [number, number] | null;
  /** Path relativizer for reporting. */
  rel: (file: string) => string;
  /** Optional location mapper (preprocessed-unit line -> original file/line). */
  mapLocation?: (line: number) => { file: string; line: number };
  /** Optional snippet source when texts are preprocessed units. */
  snippetText?: string;
  /** Shared per-translation-unit positions and token hits, when available. */
  lexicalIndex?: LexicalIndex;
}

export function analyzeSemantics(input: SemanticsInput): Finding[] {
  const findings: Finding[] = [];
  const push = (rule: string, severity: Finding['severity'], file: string, line: number, message: string, snippet: string) => {
    // When analyzing a preprocessed unit, map the output line back to the
    // original source file/line for reporting.
    let reportFile = file;
    let reportLine = line;
    if (input.mapLocation && (file === '<unit>' || file === '')) {
      const loc = input.mapLocation(line);
      reportFile = loc.file;
      reportLine = loc.line;
    }
    findings.push({
      rule, severity, category: 'semantics',
      file: input.rel(reportFile), line: reportLine, column: 1, message,
      snippet: snippet.slice(0, 200),
      contextHash: '',
    });
  };

  // Closure-wide macro table (raw text, all branches, first definition wins)
  // for resolving macro-parameterized annotations and states.
  const closureDefines = new Map<string, string>();
  for (const [, text] of input.texts) {
    for (const [k, v] of collectDefines(text)) {
      if (!closureDefines.has(k)) closureDefines.set(k, v);
    }
  }
  /** Resolve a macro name to a concrete token (e.g. a format name). */
  const macroToken = (raw: string): string => {
    const resolved = resolveDefine(raw, closureDefines);
    const unq = unquoteString(resolved);
    return (unq ?? resolved).trim();
  };

  for (const [file, mod] of input.modules) {
    const text = input.texts.get(file) ?? '';
    const lineStarts = input.lexicalIndex?.text === text ? input.lexicalIndex.lineStarts : lineStartsOf(text);
    const snippet = (line: number) => {
      const start = lineStarts[line - 1] ?? 0;
      const end = text.indexOf('\n', start);
      return text.slice(start, end < 0 ? undefined : end).trim();
    };

    for (const tex of mod.textures) {
      if (tex.source !== null) {
        // Literal sources are concrete filenames already; identifier sources
        // are macro names and compound sources are C-preprocessor string
        // concatenations (e.g. `"dir/" FILE_MACRO`), all resolved through the
        // closure define table via the shared resolver. Sources that remain
        // unresolvable cannot be judged from raw text.
        const concrete = resolveAnnotationString(tex.source, closureDefines);
        if (concrete !== null) {
          const resolved = input.textureResolver(concrete);
          if (resolved === null) {
            push('SEM-MISSING-TEXTURE-SOURCE', 'error', file, tex.line,
              `Texture '${tex.name}' references source image '${concrete}' which cannot be found in any texture search path.`, snippet(tex.line));
          } else {
            if (input.imageDims) {
              const dims = input.imageDims(resolved);
              if (dims && tex.width !== null && (dims[0] !== tex.width || dims[1] !== (tex.height ?? dims[1]))) {
                // Runtime semantics (ReShade runtime.cpp update_texture): the
                // texture resource is created with the DECLARED dimensions and
                // the source image is resized to them (stbir_resize). A size
                // mismatch is therefore a resize/stretch directive — often
                // fully intentional (e.g. a mask stretched to screen
                // resolution), never a compile defect — so surface it as
                // information for author awareness, not as a warning.
                push('SEM-TEXTURE-SIZE-MISMATCH', 'info', file, tex.line,
                  `Texture '${tex.name}' declares ${tex.width}x${tex.height ?? '?'} but its source image '${concrete}' is ${dims[0]}x${dims[1]}. Informational: ReShade creates the texture with the declared dimensions and resizes the image to them at load (verify the resize/stretch is intended).`,
                  snippet(tex.line));
              }
            }
          }
        }
      }
      if (tex.format !== null && !VALID_TEXTURE_FORMATS.has(tex.format.toUpperCase())) {
        // Macro formats (e.g. Format = TEXFORMAT) resolve through defines; only
        // provably-invalid concrete names are flagged.
        const resolvedFormat = macroToken(tex.format).toUpperCase();
        if (!VALID_TEXTURE_FORMATS.has(resolvedFormat)) {
          const isIdent = /^[A-Za-z_][A-Za-z0-9_]*$/.test(tex.format);
          if (!isIdent || closureDefines.has(tex.format) || resolvedFormat !== tex.format.toUpperCase()) {
            push('SEM-INVALID-TEXTURE-FORMAT', 'error', file, tex.line,
              `Texture '${tex.name}' uses unknown format '${tex.format}'. Valid formats: ${[...VALID_TEXTURE_FORMATS].join(', ')}.`, snippet(tex.line));
          }
        }
      }
      if (tex.width !== null && tex.width <= 0) {
        push('SEM-INVALID-TEXTURE-SIZE', 'error', file, tex.line,
          `Texture '${tex.name}' has non-positive Width ${tex.width}.`, snippet(tex.line));
      }
    }

    for (const s of mod.samplers) {
      if (!s.texture) {
        push('SEM-SAMPLER-WITHOUT-TEXTURE', 'warning', file, s.line,
          `Sampler '${s.name}' has no Texture state; sampling it is undefined.`, snippet(s.line));
      }
      for (const key of Object.keys(s.states)) {
        if (!VALID_SAMPLER_STATES.has(key)) {
          push('SEM-UNKNOWN-SAMPLER-STATE', 'warning', file, s.line,
            `Sampler '${s.name}' uses unrecognized state '${key}'.`, snippet(s.line));
        }
      }
    }

    for (const u of mod.uniforms) {
      const src = u.annotations.source !== undefined ? (macroToken(u.annotations.source) ?? '') : undefined;
      if (src !== undefined && src !== '' && !VALID_UNIFORM_SOURCES.has(src)) {
        push('SEM-INVALID-UNIFORM-SOURCE', 'error', file, u.line,
          `Uniform '${u.name}' uses unknown source '${src}'. Valid sources: ${[...VALID_UNIFORM_SOURCES].join(', ')}.`, snippet(u.line));
      }
      const uiTypeRaw = u.annotations.ui_type;
      const uiType = uiTypeRaw !== undefined ? (macroToken(uiTypeRaw) ?? '') : undefined;
      if (uiType !== undefined && uiType !== '' && !VALID_UI_TYPES.has(uiType)) {
        push('SEM-INVALID-UI-TYPE', 'error', file, u.line,
          `Uniform '${u.name}' uses unknown ui_type '${uiType}'. Valid types: ${[...VALID_UI_TYPES].join(', ')}.`, snippet(u.line));
      }
      const uiMin = u.annotations.ui_min !== undefined ? Number(u.annotations.ui_min) : null;
      const uiMax = u.annotations.ui_max !== undefined ? Number(u.annotations.ui_max) : null;
      if (uiMin !== null && uiMax !== null && Number.isFinite(uiMin) && Number.isFinite(uiMax) && uiMin > uiMax) {
        push('SEM-UI-MIN-MAX-INVERTED', 'error', file, u.line,
          `Uniform '${u.name}' has ui_min (${uiMin}) greater than ui_max (${uiMax}).`, snippet(u.line));
      }
      const uiStep = u.annotations.ui_step !== undefined ? Number(u.annotations.ui_step) : null;
      if (uiStep !== null && Number.isFinite(uiStep) && uiStep <= 0) {
        push('SEM-UI-STEP-NONPOSITIVE', 'warning', file, u.line,
          `Uniform '${u.name}' has non-positive ui_step (${uiStep}).`, snippet(u.line));
      }
      if (uiType === 'combo' && u.annotations.ui_items === undefined) {
        push('SEM-COMBO-WITHOUT-ITEMS', 'warning', file, u.line,
          `Uniform '${u.name}' is a combo but has no ui_items annotation.`, snippet(u.line));
      }
    }

    for (const t of mod.techniques) {
      if (t.passes.length === 0) {
        push('SEM-TECHNIQUE-WITHOUT-PASS', 'warning', file, t.line,
          `Technique '${t.name}' has no passes; it does nothing.`, snippet(t.line));
      }
      for (const p of t.passes) {
        for (const key of Object.keys(p.states)) {
          // Macro-generated states (raw-file parse) only exist after preprocessing.
          if (p.states[key] === '<macro>') continue;
          if (!VALID_PASS_STATES.has(key)) {
            push('SEM-UNKNOWN-PASS-STATE', 'error', file, p.line,
              `Pass in technique '${t.name}' uses unknown state '${key}'. Valid states are documented in the FX reference.`, snippet(p.line));
          }
        }
        if (p.entryPoints.length === 0 && !p.macroStates) {
          push('SEM-PASS-WITHOUT-ENTRY-POINT', 'error', file, p.line,
            `Pass in technique '${t.name}' declares neither a PixelShader nor a ComputeShader.`, snippet(p.line));
        }
        // NOTE: render-target existence is validated by the real compiler
        // (undeclared identifiers are compile errors), so it is deliberately
        // not re-checked here; raw-text checking would false-positive on
        // namespaced and macro-declared textures.
      }
    }

    // Storage objects that are never referenced by any pass or code (advisory).
    for (const st of mod.storage) {
      const first = text.indexOf(st.name);
      const used = first >= 0 && text.indexOf(st.name, first + st.name.length) >= 0;
      if (!used) {
        push('SEM-UNUSED-STORAGE', 'info', file, st.line,
          `Storage object '${st.name}' is declared but never referenced.`, snippet(st.line));
      }
    }

    // Dead mip reads: a texture with MipLevels > 1 whose mip chain can never
    // contain data beyond mip 0, but is sampled at an explicit literal level
    // > 0. The runtime clears mip 0 and generates the full chain ONCE at
    // texture creation (from the cleared data => all zeros), and regenerates
    // mips per frame only after a pass that renders to the texture with
    // GenerateMipmaps = true (source/runtime.cpp). File-backed textures load
    // real mip chains; storage objects can write arbitrary levels, so both
    // are excluded. Any literal-level read > 0 of such a texture is therefore
    // a provably constant zero sample - dead logic and wasted ALU/bandwidth.
    {
      const lineOfPos = (pos: number): number => lineOf(lineStarts, pos);
      const candidates = new Map<string, { name: string; line: number; levels: number }>();
      for (const tex of mod.textures) {
        if (tex.source !== null) continue;                 // image-backed: real mips
        if (tex.mipLevels === null || tex.mipLevels <= 1) continue;
        if (mod.storage.some((st) => st.texture === tex.name)) continue; // storage can write mips
        // The vendored compiler accepts both spellings as exact aliases
        // (vendor/source/effect_parser_stmt.cpp: "GenerateMipmaps" ||
        // "GenerateMipMaps"), so both must be honored here; checking only
        // one produced false-positive dead-mip findings for upstream
        // effects using the capital-M form (e.g. Barbatos BaBa_Launcher).
        const generated = mod.techniques.some((t) => t.passes.some((p) =>
          /^(true|1)$/i.test((p.states.GenerateMipmaps ?? p.states.GenerateMipMaps) ?? '') && p.renderTargets.includes(tex.name)));
        if (generated) continue;
        candidates.set(tex.name, { name: tex.name, line: tex.line, levels: tex.mipLevels });
      }
      if (candidates.size > 0) {
        const samplerToTex = new Map<string, { name: string; line: number; levels: number }>();
        for (const smp of mod.samplers) {
          const t = smp.texture !== null ? candidates.get(smp.texture) : undefined;
          if (t) samplerToTex.set(smp.name, t);
        }
        if (samplerToTex.size > 0) {
          const mipReads: { pos: number; sampler: string; tex: { name: string; line: number; levels: number }; level: number }[] = [];
          for (const hit of scanCode(text, new Set([...SAMPLE_INTRINSICS]), input.lexicalIndex)) {
            if (hit.args === undefined) continue;
            // tex2Dlod(s, float4(uv, bias, level)) / tex*Dlod variants: level = 4th component of arg 2.
            if (hit.name.endsWith('lod') && hit.args.length >= 2) {
              const ctor = /^\s*float4\s*\((.*)\)\s*$/.exec(hit.args[1].trim());
              if (ctor) {
                // The float4 is (coord, bias, lod) in every legal spelling:
                // float4(uv, 0, 2), float4(x, y, z, w), float4(uv3, 2)... the
                // LAST top-level component is always the LOD.
                const parts = splitTopLevel(ctor[1]);
                if (parts.length >= 2) {
                  const lit = parseLiteral(parts[parts.length - 1]);
                  if (lit && lit.value > 0) {
                    const smp = hit.args[0].trim();
                    const tex = samplerToTex.get(smp);
                    if (tex) mipReads.push({ pos: hit.pos, sampler: smp, tex, level: lit.value });
                  }
                }
              }
            }
            // tex2Dfetch(s, coords, level): level = arg 3.
            if (hit.name.endsWith('fetch') && hit.args.length >= 3) {
              const lit = parseLiteral(hit.args[2]);
              if (lit && lit.value > 0) {
                const smp = hit.args[0].trim();
                const tex = samplerToTex.get(smp);
                if (tex) mipReads.push({ pos: hit.pos, sampler: smp, tex, level: lit.value });
              }
            }
          }
          const seenAt = new Set<string>();
          for (const r of mipReads) {
            const key = `${r.tex.name}@${r.level}`;
            if (seenAt.has(key)) continue;
            seenAt.add(key);
            push('SEM-DEAD-MIP-READ', 'warning', file, lineOfPos(r.pos),
              `Sampler '${r.sampler}' reads mip level ${r.level} of texture '${r.tex.name}', but that mip chain is never generated (no pass renders to it with GenerateMipmaps = true; the runtime only generates mips once at creation, from cleared data). The sampled value is provably always zero - dead logic and wasted bandwidth. Either set GenerateMipmaps on the writing pass (activates the feature, a visual change) or fold the constant.`, snippet(lineOfPos(r.pos)));
          }
        }
      }
    }
  }

  return findings;
}
