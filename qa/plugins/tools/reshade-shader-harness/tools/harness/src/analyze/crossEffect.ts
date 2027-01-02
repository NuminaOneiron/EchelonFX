/**
 * Cross-effect texture collision analysis.
 *
 * The ReShade runtime merges SAME-NAMED texture declarations across every
 * loaded effect (source/runtime.cpp, load_effect): when a texture name is
 * already registered by an earlier effect, the runtime
 *   - hard-fails the new effect with
 *     "another effect (...) already created a texture with the same name but
 *     different semantic" when the semantics differ (this is what broke
 *     SweetFX/SMAA.fx against dragoncosmico/FakeRaytracingFull.fx: both
 *     declared a global-scope `depthTex`, one pooled scratch, one `: DEPTH`),
 *   - warns with "... same name but different dimensions" and SILENTLY keeps
 *     the first declaration when a non-semantic texture's description
 *     (width/height/depth/levels/format) differs (this is what silently
 *     rebound dragoncosmico/SSVS.fx's RGBA8 `ShadowTex` onto
 *     NiceGuy_Lamps.fx's R16f buffer), and
 *   - warns on differing `source` image annotations.
 *
 * Namespaced declarations (e.g. `namespace DH_UBER_RT_0206 { texture T; }`)
 * get a mangled unique name (V__DH_UBER_RT_0206__T) and never collide with
 * global-scope names.
 *
 * Declaration data comes from the vendored compiler's `--dump-textures`
 * output: the parsed module is the authoritative source for resolved
 * descriptions (const-folded dimensions — `Width = 800 / 2` becomes 400 —
 * scope-mangled unique names, semantic, format enum, levels, and the
 * pooled/source annotations). Textual scanning cannot do this correctly.
 *
 * Pooled textures (`pooled = true`) with identical descriptions are
 * INTENTIONALLY shared memory by design and produce no finding.
 *
 * This check is inherently codebase-wide: per-effect compilation cannot see
 * it, which is exactly why it must run over every effect's declarations
 * together.
 */
import type { Finding } from '../types.ts';
import * as fs from 'node:fs';

export interface TextureDecl {
  /** Codebase-relative effect file this declaration lives in. */
  effect: string;
  /** Scope-mangled unique name from the compiler (e.g. `V__NS__name`). */
  uniqueName: string;
  /** Declared (unmangled) name. */
  name: string;
  semantic: string;
  width: number;
  height: number;
  depth: number;
  levels: number;
  /** reshadefx texture_format enum value (numeric). */
  format: number;
  pooled: boolean;
  source: string;
  /** Best-effort declaration line in the effect's raw source (0 = unknown). */
  srcLine: number;
}

/**
 * Parse the tab-separated `--dump-textures` output of one effect.
 * Lines: `TEX\t<unique_name>\t<name>\t<semantic>\t<w>\t<h>\t<d>\t<levels>\t<format>\t<pooled>\t<source>`
 */
export function parseTextureDump(dumpText: string, effect: string, rawSource?: string): TextureDecl[] {
  const out: TextureDecl[] = [];
  for (const line of dumpText.split('\n')) {
    if (!line.startsWith('TEX\t')) continue;
    const f = line.split('\t');
    if (f.length < 11) continue;
    const name = f[2];
    out.push({
      effect,
      uniqueName: f[1],
      name,
      semantic: f[3],
      width: Number.parseInt(f[4], 10),
      height: Number.parseInt(f[5], 10),
      depth: Number.parseInt(f[6], 10),
      levels: Number.parseInt(f[7], 10),
      format: Number.parseInt(f[8], 10),
      pooled: f[9] === '1',
      source: f[10],
      srcLine: findDeclLine(rawSource, name),
    });
  }
  return out;
}

/** Best-effort: line of the texture's declaration in the raw effect source. */
export function findDeclLine(rawSource: string | undefined, name: string): number {
  if (!rawSource) return 0;
  const re = new RegExp('^[ \\t]*texture[123D]?[ \\t]+' + name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '\\b', 'm');
  const m = re.exec(rawSource);
  if (m) return rawSource.slice(0, m.index).split('\n').length;
  return 0;
}

export interface CollisionResult {
  findings: Finding[];
  /** Total distinct texture names seen (for reporting). */
  textureNames: number;
  /** Number of effects scanned. */
  effects: number;
}

function describe(d: TextureDecl): string {
  return `${d.width}x${d.height}x${d.depth} format=${d.format} levels=${d.levels}`;
}

/**
 * Simulate the runtime's cross-effect texture merging over all declarations
 * and report every name that would warn, silently rebind, or hard-fail.
 *
 * Findings are grouped per texture name (one finding lists every affected
 * effect) so shared-by-design textures do not explode into pairwise noise.
 */
export function checkTextureCollisions(decls: TextureDecl[]): CollisionResult {
  const byName = new Map<string, TextureDecl[]>();
  const effects = new Set<string>();
  for (const d of decls) {
    effects.add(d.effect);
    const list = byName.get(d.uniqueName) ?? [];
    list.push(d);
    byName.set(d.uniqueName, list);
  }

  const findings: Finding[] = [];
  const push = (rule: string, severity: Finding['severity'], primary: TextureDecl, message: string) => {
    findings.push({
      rule,
      severity,
      category: 'semantics',
      file: primary.effect,
      line: primary.srcLine,
      column: 1,
      message,
      snippet: `texture ${primary.name}`,
      contextHash: '',
    });
  };

  for (const [uniqueName, ds] of [...byName.entries()].sort((a, b) => a[0].localeCompare(b[0]))) {
    if (ds.length < 2) continue;
    ds.sort((a, b) => a.effect.localeCompare(b.effect));
    const first = ds[0];
    const list = ds.map((d) => d.effect).join(', ');
    const where = `${uniqueName} declared in: ${list}`;

    // 1) Semantic conflicts hard-fail the later effect in the runtime.
    const semanticGroups = new Map<string, TextureDecl[]>();
    for (const d of ds) {
      const g = semanticGroups.get(d.semantic) ?? [];
      g.push(d);
      semanticGroups.set(d.semantic, g);
    }
    if (semanticGroups.size > 1) {
      const variants = [...semanticGroups.entries()]
        .map(([sem, g]) => `${g.map((d) => d.effect).join(', ')} (${sem === '' ? 'none (scratch)' : `:${sem}`})`)
        .join(' vs ');
      push('SEM-TEX-NAME-SEMANTIC-CONFLICT', 'error', first,
        `Texture '${first.name}' is declared with different semantics across effects — ${variants}. The ReShade runtime hard-fails the later effect with "another effect already created a texture with the same name but different semantic". Rename one of the declarations. [${where}]`);
      continue;
    }

    // Same semantic from here on. Semantic textures (DEPTH/COLOR/...) that
    // agree merge fine by design; only non-semantic ones can silently rebind.
    if (first.semantic !== '') continue;

    // 2) Description conflicts silently rebind to the first declaration.
    const descGroups = new Map<string, TextureDecl[]>();
    for (const d of ds) {
      const g = descGroups.get(describe(d)) ?? [];
      g.push(d);
      descGroups.set(describe(d), g);
    }
    if (descGroups.size > 1) {
      const variants = [...descGroups.entries()]
        .map(([desc, g]) => `${g.map((d) => d.effect).join(', ')} (${desc})`)
        .join(' vs ');
      push('SEM-TEX-NAME-DESCRIPTION-CONFLICT', 'error', first,
        `Texture '${first.name}' is declared with different descriptions across effects — ${variants}. The runtime warns "... different dimensions" and silently keeps the first declaration, so every other effect runs on the wrong texture. Harmonize the declarations (resolved dimensions are what matter) or rename them. [${where}]`);
      continue;
    }

    // 3) Source image conflicts silently share the first image.
    const srcGroups = new Map<string, TextureDecl[]>();
    for (const d of ds) {
      const g = srcGroups.get(d.source) ?? [];
      g.push(d);
      srcGroups.set(d.source, g);
    }
    if (srcGroups.size > 1) {
      const variants = [...srcGroups.entries()]
        .map(([src, g]) => `${g.map((d) => d.effect).join(', ')} (${src === '' ? 'no source' : `source=${src}`})`)
        .join(' vs ');
      push('SEM-TEX-NAME-SOURCE-CONFLICT', 'error', first,
        `Texture '${first.name}' is declared with different 'source' images across effects — ${variants}. The runtime warns and the later declarations silently share the first image. [${where}]`);
      continue;
    }

    // 4) Identical non-pooled scratch: one shared texture object across
    // effects (writes visible across effects). Intentional chaining for some
    // packs (shared frameworks), a latent hazard for others: informational,
    // allowlistable per group with a reason.
    if (!first.pooled) {
      push('SEM-TEX-NAME-SHARED-SCRATCH', 'info', first,
        `Non-pooled scratch texture '${first.name}' is declared identically in ${ds.length} effects; they share ONE texture object, so writes from any effect are visible to the others (${list}). Allowlist with a reason if this chaining is intentional, or mark the declarations pooled/unique otherwise. [${where}]`);
    }
    // pooled + identical description: by-design memory pooling, no finding.
  }

  return { findings, textureNames: byName.size, effects: effects.size };
}

/**
 * Read + parse one dump file; returns null when it is missing/unreadable.
 * `onError` (optional) receives the exact read failure so callers can report
 * the real cause (missing vs. unreadable/corrupt) instead of a generic
 * "no dump" message — silent error swallowing is a harness anti-pattern.
 */
export function loadTextureDump(dumpFile: string, effect: string, rawSourceFile?: string, onError?: (message: string) => void): TextureDecl[] | null {
  try {
    const dump = fs.readFileSync(dumpFile, 'utf8');
    const raw = rawSourceFile && fs.existsSync(rawSourceFile) ? fs.readFileSync(rawSourceFile, 'utf8') : undefined;
    return parseTextureDump(dump, effect, raw);
  } catch (err) {
    onError?.(`texture dump for ${effect} could not be read: ${(err as Error).message}`);
    return null;
  }
}
