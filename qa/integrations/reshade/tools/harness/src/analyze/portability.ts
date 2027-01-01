/**
 * Portability analysis: static capability rules mapping FX features onto the
 * supported target matrix (D3D9/10/11/12, OpenGL, Vulkan).
 *
 * These rules explain WHY a target may fail and flag constructs that compile
 * but behave differently per API. The actual per-target compile results from
 * the vendored compiler remain the authoritative signal; these findings add
 * actionable, target-tagged explanations.
 *
 * Grounding (crosire/reshade source + FX reference):
 *  - tex2Dgather / tex2Dfetch require shader model 4+ (D3D10+); D3D9 is SM3.
 *  - Integer bitwise ops require SM4+ (D3D9 has no integer ALU).
 *  - Compute shaders (pass ComputeShader state, storage objects, tex*Dstore)
 *    require D3D11+ / GL 4.3+ / Vulkan. Runtime gates storage access on
 *    renderer_id >= 0xb000.
 *  - tex2Dms* requires a multisampled texture binding (MSAA back buffer).
 *  - discard is not valid in compute shaders.
 */
import type { Finding, FxModule } from '../types.ts';
import { SAMPLE_INTRINSICS, scanCode, type LexicalIndex } from './shared.ts';

export interface PortabilityInput {
  preprocessed: string;
  module: FxModule;               // parsed from the preprocessed unit
  mapperFileFor: (line: number) => { file: string; line: number };
  unitName: string;
  textLineOfPos: (pos: number) => number;
  lineStarts: number[];
  lexicalIndex?: LexicalIndex;
}

function snippetAt(text: string, lineStarts: number[], line: number): string {
  const start = lineStarts[line - 1] ?? 0;
  const end = text.indexOf('\n', start);
  return text.slice(start, end < 0 ? undefined : end).trim().slice(0, 200);
}

export function analyzePortability(input: PortabilityInput): Finding[] {
  const { preprocessed, module } = input;
  const findings: Finding[] = [];
  const text = preprocessed;

  const push = (rule: string, severity: Finding['severity'], targets: string[], message: string, pos: number) => {
    const outLine = input.textLineOfPos(pos);
    const loc = input.mapperFileFor(outLine);
    findings.push({
      rule,
      severity,
      category: 'portability',
      file: loc.file,
      line: loc.line,
      column: 1,
      message: `${message} [affected targets: ${targets.join(', ')}]`,
      snippet: snippetAt(text, input.lineStarts, outLine),
      contextHash: '',
      target: targets.join(','),
    });
  };

  // Feature usage from calls.
  const wanted = new Set<string>(SAMPLE_INTRINSICS);
  const hits = scanCode(text, wanted, input.lexicalIndex);
  for (const hit of hits) {
    if (hit.kind !== 'call') continue;
    if (/^tex(1D|2D|3D)?gather/.test(hit.name) || hit.name === 'tex2Dgather' || hit.name === 'tex2Dgatheroffset') {
      push('PORT-SM4-GATHER', 'warning', ['d3d9-sm30'],
        `Texture gather intrinsic '${hit.name}' requires shader model 4+; it is not available on Direct3D 9.`, hit.pos);
    } else if (hit.name.endsWith('fetch')) {
      push('PORT-SM4-FETCH', 'warning', ['d3d9-sm30'],
        `Texel fetch intrinsic '${hit.name}' requires shader model 4+; it is not available on Direct3D 9.`, hit.pos);
    } else if (hit.name === 'tex2Dms' || hit.name === 'tex2Dmscmp') {
      push('PORT-MSAA-REQUIRED', 'info', ['*'],
        `'${hit.name}' requires a multisampled texture binding; it only works when the bound texture was created with > 1 sample count (e.g. MSAA back buffer).`, hit.pos);
    } else if (hit.name === 'tex2Dstore' || hit.name === 'tex3Dstore') {
      push('PORT-CS-STORAGE-WRITE', 'info', ['d3d9-sm30', 'd3d10-sm40', 'opengl-glsl<4.3'],
        `Storage write '${hit.name}' requires compute shader support (D3D11+, GL 4.3+, Vulkan).`, hit.pos);
    }
  }

  // Bitwise operators (SM4+).
  const opHits = scanCode(text, new Set(), input.lexicalIndex);
  for (const hit of opHits) {
    if (hit.kind !== 'operator') continue;
    if (hit.name === '<<' || hit.name === '>>' || hit.name === '&' || hit.name === '|' || hit.name === '^') {
      push('PORT-SM4-BITWISE', 'warning', ['d3d9-sm30'],
        `Integer bitwise operator '${hit.name}' requires shader model 4+ integer ALU; D3D9 (SM3) has no integer arithmetic.`, hit.pos);
    }
  }

  // Compute shaders and storage objects.
  for (const t of module.techniques) {
    for (const pass of t.passes) {
      for (const ep of pass.entryPoints) {
        if (ep.kind === 'compute') {
          const pos = text.indexOf(`technique ${t.name}`);
          const rel = Math.max(0, pos);
          push('PORT-COMPUTE-PASS', 'warning', ['d3d9-sm30', 'd3d10-sm40', 'opengl-glsl<4.3'],
            `Technique '${t.name}' pass uses a compute shader; compute is not available on D3D9/D3D10 and requires GL 4.3+ on OpenGL.`, rel);
        }
      }
    }
  }
  for (const st of module.storage) {
    const pos = text.indexOf(st.name);
    push('PORT-STORAGE-OBJECT', 'info', ['d3d9-sm30', 'd3d10-sm40', 'opengl-glsl<4.3'],
      `Storage object '${st.name}' requires compute shader support (D3D11+, GL 4.3+, Vulkan); the runtime gates UAV access on D3D11-class renderers.`, Math.max(0, pos));
  }

  // discard inside compute entry points: find compute entry functions, look for 'discard' in their bodies.
  const computeEntryNames = new Set<string>();
  for (const t of module.techniques) for (const p of t.passes) for (const ep of p.entryPoints) if (ep.kind === 'compute') computeEntryNames.add(ep.name);
  for (const fn of module.functions) {
    if (!computeEntryNames.has(fn.name)) continue;
    const body = text.slice(fn.bodyStart, fn.bodyEnd);
    const discardRe = /\bdiscard\b/g;
    let dm: RegExpExecArray | null;
    while ((dm = discardRe.exec(body)) !== null) {
      push('PORT-DISCARD-IN-COMPUTE', 'error', ['*'],
        `'discard' is not valid inside compute shader '${fn.name}'.`, fn.bodyStart + dm.index);
    }
  }

  // Named integer/float constants (static const NAME = literal) used to
  // resolve unroll loop trip counts below; macro constants are already
  // expanded in preprocessed units, but named constants are not.
  const staticConsts = new Map<string, number>();
  {
    const constRe = /(?:^|[{;\n])\s*(?:static\s+)?const\s+(?:int|uint|float|half)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)[fFhHlLuU]*\s*;/g;
    let cm: RegExpExecArray | null;
    while ((cm = constRe.exec(text)) !== null) {
      if (!staticConsts.has(cm[1])) staticConsts.set(cm[1], Number.parseFloat(cm[2]));
    }
  }

  // Forced [unroll] on loops that sample textures or contain break: several
  // D3D drivers fail such shaders wholesale with X3511 ("unable to unroll
  // loop, loop does not appear to terminate in a timely manner (N iterations)
  // or unrolled loop is too large"). Observed in the wild: a 32-iteration
  // ray march with a dynamic break and tex2D inside failed in The Callisto
  // Protocol (D3D12) with "(313 iterations)". The canonical form for
  // sampling loops is [loop] (dynamic execution, honors early-out, smaller
  // unrolled footprint and register pressure).
  {
    const unrollRe = /\[unroll(\s*\((\d+)\))?\]/g;
    let um: RegExpExecArray | null;
    while ((um = unrollRe.exec(text)) !== null) {
      // Only attribute tokens followed by a for-loop matter.
      let k = um.index + um[0].length;
      while (k < text.length && /\s/.test(text[k])) k++;
      if (text.slice(k, k + 3) !== 'for') continue;

      // Calibration to the observed X3511 hazard class: d3dcompiler only
      // ATTEMPTS a full unroll when it can resolve a trip count (literal or
      // named constant). Dynamic-bound [unroll] loops fall back to real loops
      // gracefully on every mainstream driver (a battle-tested pattern), and
      // small literal tap loops (the classic 2/4/8-tap forms) are idiomatic.
      // The hazard is a RESOLVABLE trip count >= 16 on a loop that samples
      // or breaks (the wild case: a 32-iteration march with a break that the
      // driver flattened and rejected as "313 iterations").
      let bound: number | null = null; // null = not statically resolvable
      {
        // for (init; cond; inc) - extract the comparison bound of the condition.
        let p2 = k + 3;
        while (p2 < text.length && /\s/.test(text[p2])) p2++;
        if (text[p2] === '(') {
          const close = (() => { let d = 0; let q = p2; while (q < text.length) { if (text[q] === '(') d++; else if (text[q] === ')') { d--; if (d === 0) return q; } q++; } return -1; })();
          if (close > 0) {
            const header = text.slice(p2 + 1, close);
            const condM = /;\s*[^;]*?(?:<=|<|!=)\s*([^;]+?)\s*;/.exec(header);
            if (condM) {
              const raw = condM[1].trim();
              const lit = /^([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)[fFhHlLuU]*$/.exec(raw);
              if (lit) bound = Number.parseFloat(lit[1]);
              else if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(raw)) {
                const fromConst = staticConsts.get(raw);
                if (fromConst !== undefined) bound = fromConst;
              }
            }
          }
        }
      }
      const explicitCount = um[2] !== undefined ? Number.parseInt(um[2], 10) : null;
      const iterations = explicitCount !== null ? explicitCount : bound;
      // Not statically resolvable, or a small idiomatic tap count: not a hazard.
      if (iterations === null || iterations < 16) continue;
      // Skip whitespace to the loop header's opening paren.
      let p = k + 3;
      while (p < text.length && /\s/.test(text[p])) p++;
      if (text[p] !== '(') continue;
      // Find the header's matching close paren.
      let depth = 0;
      while (p < text.length) {
        if (text[p] === '(') depth++;
        else if (text[p] === ')') {
          depth--;
          if (depth === 0) { p++; break; }
        }
        p++;
      }
      // Body: braced block, or single statement up to ';'.
      let q = p;
      while (q < text.length && /\s/.test(text[q])) q++;
      let body = '';
      if (text[q] === '{') {
        let bdepth = 0;
        const bStart = q;
        while (q < text.length) {
          const ch = text[q];
          if (ch === '"') { q++; while (q < text.length && text[q] !== '"') { if (text[q] === '\\') q++; q++; } q++; continue; }
          if (ch === '{') bdepth++;
          else if (ch === '}') {
            bdepth--;
            if (bdepth === 0) { q++; break; }
          }
          q++;
        }
        body = text.slice(bStart, q);
      } else {
        const sStart = q;
        while (q < text.length && text[q] !== ';' && text[q] !== '{' && text[q] !== '}') q++;
        body = text.slice(sStart, q);
      }
      // Calls only: scanCode also emits bitwise-operator hits (for the
      // SM4 rules); a division inside the loop must never count as a sample.
      const samples = scanCode(body, SAMPLE_INTRINSICS).filter((h) => h.kind === 'call');
      const hasBreak = /\bbreak\s*;/.test(body);
      if (samples.length > 0 || hasBreak) {
        const why = samples.length > 0
          ? `contains ${samples.length} texture sampling call(s)${hasBreak ? ' and a break' : ''}`
          : 'contains a break';
        push('PORT-UNROLL-SAMPLE-LOOP', 'warning', ['*'],
          `Forced [unroll] on a loop that ${why}. Some D3D drivers reject such shaders with X3511 "unable to unroll loop ... or unrolled loop is too large" (observed: 32-iteration ray march failed as "(313 iterations)" on D3D12). Use [loop] for sampling/early-out loops.`, um.index);
      }
    }
  }

  return findings;
}
