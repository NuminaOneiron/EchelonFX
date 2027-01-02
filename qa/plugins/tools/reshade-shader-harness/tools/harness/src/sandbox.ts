/**
 * Sandbox preparation: copy a shader group and its full resolved dependency
 * closure into an isolated working directory, mirroring the source tree
 * layout so include/texture resolution behaves identically.
 *
 * The sandbox is the ONLY thing tests mutate; production shader sources are
 * never modified during validation.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { copyFile, ensureDir, isDir, isFile, makeRunId, normalizeSlashes, readJson, sha256, timestamp, walkFiles, writeJson } from './util.ts';
import type { ResolvedConfig } from './config.ts';
import type { GroupInfo, SandboxManifest } from './types.ts';
import type { Logger } from './log.ts';
import { buildDependencyGraph, resolveTexture } from './deps.ts';
import { collectDefines, parseFile, resolveAnnotationString } from './fxlang.ts';
import { defaultScenario, preprocessEffectFile } from './compile.ts';
import { assertCodebaseFresh } from './backup.ts';

export interface Sandbox {
  runId: string;
  group: string;
  root: string;          // sandbox/working/<runId>
  shadersRoot: string;   // sandbox/working/<runId>/Shaders
  texturesRoot: string;  // sandbox/working/<runId>/Textures
  manifest: SandboxManifest;
}

/** Discover shader groups: one per subdirectory of the shaders root.
 *  Directories containing only headers (.fxh/.h) are groups too: their
 *  coverage.headers gate fails until header-harness fixtures provide entry
 *  effects, so library packages are never silently invisible. */
export function discoverGroups(cfg: ResolvedConfig, shadersRoot?: string): GroupInfo[] {
  const root = shadersRoot ?? cfg.shadersRoot;
  const groups: GroupInfo[] = [];
  if (!isDir(root)) return groups;
  const entries = walkFiles(root);
  const byDir = new Map<string, { effects: string[]; presets: string[]; headers: string[] }>();
  for (const f of entries) {
    const rel = path.relative(root, f);
    if (rel.startsWith('..')) continue;
    const dir = path.dirname(rel) === '.' ? '' : path.dirname(rel);
    // Top-level dirs (first path segment) are groups; root files are only a
    // pseudo-group when explicitly enabled.
    const top = dir.split(path.sep)[0] ?? '';
    if (!top) {
      if (!cfg.config.discovery.includeRootFilesAsGroup) continue;
    }
    const key = top || '<root>';
    if (!byDir.has(key)) byDir.set(key, { effects: [], presets: [], headers: [] });
    const rec = byDir.get(key)!;
    const ext = path.extname(f).toLowerCase();
    if (cfg.config.discovery.shaderExtensions.includes(ext)) rec.effects.push(f);
    else if (ext === '.ini') rec.presets.push(f);
    else if (cfg.config.discovery.includeExtensions.includes(ext)) rec.headers.push(f);
  }
  for (const [name, rec] of [...byDir.entries()].sort((a, b) => a[0].localeCompare(b[0]))) {
    if (rec.effects.length === 0 && rec.headers.length === 0) continue;
    groups.push({
      name: name === '<root>' ? '_root' : name,
      dir: name === '<root>' ? root : path.join(root, name),
      effectFiles: rec.effects.sort(),
      presetFiles: rec.presets.sort(),
    });
  }
  return groups;
}

/** Headers under the group's own directory. The _root pseudo-group owns only
 *  the headers directly in the shaders root (not those of group directories). */
export function groupHeaderFiles(cfg: ResolvedConfig, group: GroupInfo): string[] {
  const out: string[] = [];
  if (group.name === '_root') {
    for (const e of fs.readdirSync(cfg.shadersRoot, { withFileTypes: true })) {
      if (e.isFile() && /\.(fxh|h)$/i.test(e.name)) out.push(path.join(cfg.shadersRoot, e.name));
    }
  } else if (isDir(group.dir)) {
    for (const f of walkFiles(group.dir)) {
      if (/\.(fxh|h)$/i.test(f)) out.push(f);
    }
  }
  return out.sort();
}

/** Compute headers under the group's own directory that are not reachable
 *  from the validated entry set. `coveredRelPaths` holds include-closure paths
 *  relative to the shaders root (production effects + harness fixtures).
 *  Documented exclusions (non-FX data files) are honored with their reason. */
export function computeUncoveredHeaders(cfg: ResolvedConfig, group: GroupInfo, coveredRelPaths: Set<string>): string[] {
  const exclusions = cfg.config.coverage?.headerExclusions ?? [];
  const isExcluded = (h: string) => exclusions.some(
    (e) => e.group === group.name && (e.file === h || e.file === '*' || h.endsWith('/' + e.file) || e.file.endsWith('/' + h)),
  );
  return groupHeaderFiles(cfg, group)
    .map((h) => normalizeSlashes(path.relative(cfg.shadersRoot, h)))
    .filter((h) => !coveredRelPaths.has(h) && !isExcluded(h));
}

/**
 * Prepare an isolated sandbox for a group. Returns the sandbox descriptor and
 * writes a manifest. Uses an existing sandbox when runId is given.
 *
 * Besides the raw-text dependency closure, every effect file is preprocessed
 * with the vendored compiler and the macro-expanded units are scanned for
 * texture declarations as well: macro-generated declarations (e.g.
 * `TEXTURE_SRC(name, "file.png")`) are invisible to the raw-text scanner but
 * are real dependencies that must be present in the sandbox. Textures found
 * this way are copied from the source tree and recorded in the manifest under
 * `macroDeclaredTextures`.
 */
export async function prepareSandbox(cfg: ResolvedConfig, group: GroupInfo, runId?: string, overrides?: { effectSearchPaths?: string[]; textureSearchPaths?: string[]; defines?: Record<string, string> }): Promise<Sandbox> {
  // Freshness guard: refuse to create sandbox files when the working codebase
  // is behind the most recent backup (it was reverted to an earlier state and
  // must be restored first — see docs/VERSIONING-AND-BACKUPS.md).
  assertCodebaseFresh(cfg);

  const id = runId ?? makeRunId(group.name);
  const root = path.join(cfg.sandboxDir, 'working', id);
  ensureDir(root);
  const sandboxShaders = path.join(root, 'Shaders');
  const sandboxTextures = path.join(root, 'Textures');
  ensureDir(sandboxShaders);
  ensureDir(sandboxTextures);

  const effectSearchPaths = overrides?.effectSearchPaths ?? cfg.effectSearchPaths;
  const textureSearchPaths = overrides?.textureSearchPaths ?? cfg.textureSearchPaths;

  // Header-harness fixtures: thin includer effects kept under
  // fixtures/header-harnesses/<Group>/ that give library headers without an
  // in-tree effect consumer (e.g. Warp-FX/, vort_Shaders/ library packages or
  // unused library modules inside larger groups) real compile and static
  // analysis coverage. They are treated as additional entry effects.
  const harnessDir = path.join(cfg.headerHarnessRoot, group.name);
  const harnessFixtureFiles: string[] = [];
  if (isDir(harnessDir)) {
    for (const f of walkFiles(harnessDir)) {
      if (f.toLowerCase().endsWith('.fx')) harnessFixtureFiles.push(f);
    }
  }
  harnessFixtureFiles.sort();

  const entryGroup: GroupInfo = harnessFixtureFiles.length > 0
    ? { ...group, effectFiles: [...group.effectFiles, ...harnessFixtureFiles] }
    : group;
  const graph = buildDependencyGraph(entryGroup, effectSearchPaths, textureSearchPaths);
  const isFixtureFile = (f: string) => harnessFixtureFiles.includes(f);

  // Includes stored alongside a header-harness effect are copied with the
  // fixture under _harness, preserving sibling #include paths in the sandbox.
  const isHeaderHarnessFile = (f: string): boolean => {
    const rel = path.relative(harnessDir, f);
    return rel !== '' && rel !== '..'
      && !rel.startsWith(`..${path.sep}`)
      && !path.isAbsolute(rel);
  };

  const copyInto = (src: string, base: string, destBase: string) => {
    const rel = path.relative(base, src);
    copyFile(src, path.join(destBase, rel));
    return path.join(destBase, rel);
  };

  // Effects + includes live under Shaders/ mirroring their source location.
  // Header-harness effects and their local dependencies are copied together
  // under Shaders/_harness so fixture-only headers never leak into Shaders/.
  const shaderBase = cfg.shadersRoot;
  const copiedShaders: string[] = [];
  const sandboxPathOf = new Map<string, string>(); // source abs path -> sandbox abs path
  for (const f of [...graph.effects, ...graph.includes]) {
    if (isHeaderHarnessFile(f)) {
      const dest = copyInto(f, harnessDir, path.join(sandboxShaders, '_harness'));
      sandboxPathOf.set(f, dest);
      copiedShaders.push(f);
      continue;
    }
    const inShaders = !path.relative(shaderBase, f).startsWith('..');
    if (inShaders) {
      sandboxPathOf.set(f, copyInto(f, shaderBase, sandboxShaders));
    } else {
      // Include resolved outside the shaders root (e.g. fixture dir): copy
      // under Shaders/_external/<abs-path-hash> to keep resolution working.
      const hashed = sha256(f).slice(0, 12) + '_' + path.basename(f);
      const dest = path.join(sandboxShaders, '_external', hashed);
      copyFile(f, dest);
      sandboxPathOf.set(f, dest);
    }
    copiedShaders.push(f);
  }

  // Textures mirror their location under Textures/.
  const copiedTextures: string[] = [];
  for (const t of graph.textures) {
    if (!t.resolved) continue;
    const inTextures = !path.relative(cfg.texturesRoot, t.resolved).startsWith('..');
    if (inTextures) {
      copyInto(t.resolved, cfg.texturesRoot, sandboxTextures);
    } else {
      copyFile(t.resolved, path.join(sandboxTextures, '_external', path.basename(t.resolved)));
    }
    copiedTextures.push(t.resolved);
  }

  // --- enrichment: macro-expanded texture declarations -----------------------
  // Preprocess every sandbox effect with the vendored compiler and scan the
  // expanded units for texture sources. Macro-generated declarations are
  // invisible to the raw-text closure above but are real runtime dependencies;
  // copy any texture they reference from the source tree.
  const missingTextureNotes: string[] = graph.textures
    .filter((t) => !t.resolved)
    .map((t) => `${t.source} (from ${path.relative(cfg.shadersRoot, t.referencedBy)})`);
  const macroDeclaredTextures: string[] = [];
  if (isFile(cfg.fxcPath)) {
    const scenario = defaultScenario(cfg, { defines: overrides?.defines ?? {} });
    const sandboxIncludeDirs = sandboxSearchPaths({ runId: id, group: group.name, root, shadersRoot: sandboxShaders, texturesRoot: sandboxTextures, manifest: {} as SandboxManifest }).effectSearchPaths;
    const ppDir = path.join(root, '_prepare_pp');
    for (const effAbs of graph.effects) {
      const effSandbox = sandboxPathOf.get(effAbs);
      if (!effSandbox || !isFile(effSandbox)) continue;
      const effRelForPp = path.relative(sandboxShaders, effSandbox);
      const pp = await preprocessEffectFile(cfg, effSandbox, [...sandboxIncludeDirs, path.dirname(effSandbox)], scenario, path.join(ppDir, effRelForPp + '.pp'));
      if (pp === null) continue; // compile problems surface later in the matrix
      const ppModule = parseFile(pp, '<prepare-pp>');
      const ppDefines = collectDefines(pp);
      for (const tex of ppModule.textures) {
        if (!tex.source) continue;
        const concrete = resolveAnnotationString(tex.source, ppDefines);
        if (concrete === null) continue; // unjudgeable (e.g. preset-defined macro)
        const resolved = resolveTexture(concrete, textureSearchPaths);
        if (resolved === null) {
          const entry = `${concrete} (from ${effRelForPp}, macro-declared)`;
          if (!missingTextureNotes.includes(entry)) missingTextureNotes.push(entry);
          continue;
        }
        if (copiedTextures.includes(resolved)) continue;
        const inTextures = !path.relative(cfg.texturesRoot, resolved).startsWith('..');
        if (inTextures) {
          copyInto(resolved, cfg.texturesRoot, sandboxTextures);
        } else {
          copyFile(resolved, path.join(sandboxTextures, '_external', path.basename(resolved)));
        }
        copiedTextures.push(resolved);
        const relTex = path.relative(cfg.texturesRoot, resolved);
        if (!macroDeclaredTextures.includes(relTex)) macroDeclaredTextures.push(relTex);
      }
    }
  }

  // Presets found in the group directory travel along.
  const copiedPresets: string[] = [];
  for (const p of group.presetFiles) {
    copyInto(p, cfg.shadersRoot, sandboxShaders);
    copiedPresets.push(p);
  }

  // Header coverage: every header under the group's own directory must be
  // reachable from the validated entry set (production effects + harness
  // fixtures).
  const coveredRelPaths = new Set(graph.includes.map((f) => normalizeSlashes(path.relative(cfg.shadersRoot, f))));
  const uncoveredHeaders = computeUncoveredHeaders(cfg, group, coveredRelPaths);

  const manifest: SandboxManifest = {
    runId: id,
    group: group.name,
    createdAt: timestamp(),
    sourceRoot: cfg.shadersRoot,
    effects: graph.effects.filter((f) => !isFixtureFile(f)).map((f) => normalizeSlashes(path.relative(cfg.shadersRoot, f))),
    includes: graph.includes.map((f) => normalizeSlashes(path.relative(cfg.shadersRoot, f))),
    textures: copiedTextures.map((f) => normalizeSlashes(path.relative(cfg.texturesRoot, f))),
    macroDeclaredTextures,
    harnessEffects: harnessFixtureFiles.map((f) => normalizeSlashes(path.relative(harnessDir, f))),
    uncoveredHeaders,
    presets: copiedPresets.map((f) => normalizeSlashes(path.relative(cfg.shadersRoot, f))),
    missingIncludes: graph.missingIncludes.map((m) => `${m.include} (from ${path.relative(cfg.shadersRoot, m.includer)}:${m.line})`),
    missingTextures: missingTextureNotes,
  };
  writeJson(path.join(root, 'manifest.json'), manifest);

  return { runId: id, group: group.name, root, shadersRoot: sandboxShaders, texturesRoot: sandboxTextures, manifest };
}

/** Load a previously prepared sandbox by run id. */
export function loadSandbox(cfg: ResolvedConfig, runId: string): Sandbox | null {
  const root = path.join(cfg.sandboxDir, 'working', runId);
  const manifestPath = path.join(root, 'manifest.json');
  if (!isFile(manifestPath)) return null;
  const manifest = readJson<SandboxManifest>(manifestPath);
  return {
    runId,
    group: manifest.group,
    root,
    shadersRoot: path.join(root, 'Shaders'),
    texturesRoot: path.join(root, 'Textures'),
    manifest,
  };
}

/** Search paths INSIDE the sandbox mirroring the runtime's recursive setup. */
export function sandboxSearchPaths(sandbox: Sandbox): { effectSearchPaths: string[]; textureSearchPaths: string[] } {
  const collect = (base: string): string[] => {
    if (!isDir(base)) return [];
    const dirs: string[] = [];
    const visit = (dir: string) => {
      dirs.push(dir);
      for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
        if (e.isDirectory()) visit(path.join(dir, e.name));
      }
    };
    visit(base);
    return dirs.sort((a, b) => a.toLowerCase().localeCompare(b.toLowerCase()));
  };
  return { effectSearchPaths: collect(sandbox.shadersRoot), textureSearchPaths: collect(sandbox.texturesRoot) };
}

/**
 * Sandbox run-directory retention (cycle-6 hardening).
 *
 * Every pipeline run creates sandbox/working/<runId> plus sandbox/output/<runId>
 * and nothing reclaimed them except an explicit `harness clean` — repeated runs
 * grew the sandbox without bound (observed: 100 working + 97 output copies).
 * After each pipeline run this prunes all but the newest `keep` run directories
 * per kind. The live run is never pruned even when an explicit --run-id reuses
 * an older directory, and keep <= 0 disables pruning entirely (the documented
 * escape hatch for keeping full history).
 */
export function pruneSandboxRuns(cfg: ResolvedConfig, logger: Logger, currentRunId: string,
                                 keep: number = cfg.config.sandbox?.keepRuns ?? 10): number {
  if (!(keep > 0)) return 0;
  let removed = 0;
  for (const kind of ['working', 'output'] as const) {
    const dir = path.join(cfg.sandboxDir, kind);
    let entries: fs.Dirent[];
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      continue; // absent or unreadable: nothing to retain for this kind
    }
    const runs = entries
      .filter((e) => e.isDirectory())
      .map((e) => {
        const full = path.join(dir, e.name);
        let mtime = 0;
        try { mtime = fs.statSync(full).mtimeMs; } catch { /* unreadable: sorts last */ }
        return { full, name: e.name, mtime };
      })
      .sort((a, b) => b.mtime - a.mtime);
    for (const run of runs.slice(keep)) {
      if (run.name === currentRunId) continue; // the live run always survives
      fs.rmSync(run.full, { recursive: true, force: true });
      removed++;
    }
  }
  if (removed > 0)
    logger.debug(`Sandbox retention: pruned ${removed} old run director${removed === 1 ? 'y' : 'ies'} (keeping the newest ${keep})`);
  return removed;
}
