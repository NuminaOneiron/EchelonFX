/**
 * Dependency discovery and validation: #include closure and texture source
 * resolution, using ReShade-style search path semantics (including file's own
 * directory first, then the configured search paths in order).
 */
import * as path from 'node:path';
import { exists, isFile, normalizeSlashes, readFileText, walkFiles } from './util.ts';
import { collectDefines, parseFile, resolveAnnotationString, resolveDefine, scanIncludes, stripComments, unquoteString } from './fxlang.ts';
import type { FxModule, GroupInfo } from './types.ts';

// Directory-listing cache shared by the case-insensitive fallbacks below.
// The fallbacks run for every UNRESOLVED include/texture source: a single
// tree-wide audit resolves hundreds of Windows-backslash include paths (the
// iMMERSE MartysMods `.\\Dir\\file.fxh` convention, a documented known-failing
// Linux platform limitation), and each miss used to re-walk every search-path
// directory - O(unresolved x searchPaths x tree) directory walks, which cost
// ~270 s for that one group and pushed the one-shot asset audit past ten
// minutes. The cache walks each directory once per process instead; results
// are identical because walkFiles is a pure directory read and the audited
// trees are not mutated while a graph build runs (the read-only audits; the
// promote --apply write path runs in its own process). Tree-wide tools build
// many groups' graphs in one process, which is exactly the reuse the cache
// exists for.
const dirListCache = new Map<string, string[]>();
function cachedWalkFiles(dir: string): string[] {
  let entries = dirListCache.get(dir);
  if (entries === undefined) {
    entries = walkFiles(dir);
    dirListCache.set(dir, entries);
  }
  return entries;
}

/** Resolve one #include path the way ReShade does: including file's directory first, then search paths. */
export function resolveInclude(includePath: string, includerDir: string, searchPaths: string[]): string | null {
  const normalize = (p: string) => normalizeSlashes(p).replace(/\\/g, '/');
  const candidates = [path.join(includerDir, includePath), ...searchPaths.map((sp) => path.join(sp, includePath))];
  for (const c of candidates) {
    if (isFile(c)) return c;
  }
  // Case-insensitive fallback (Windows-like behavior, catches case mismatches)
  const lowerTargets = candidates.map((c) => normalize(c).toLowerCase());
  for (const sp of [includerDir, ...searchPaths]) {
    const dir = path.dirname(path.join(sp, includePath));
    if (!exists(dir)) continue;
    for (const f of cachedWalkFiles(dir)) {
      const norm = normalize(f).toLowerCase();
      const target = normalize(path.join(sp, includePath)).toLowerCase();
      if (norm === target && !lowerTargets.includes(norm)) return f;
    }
  }
  return null;
}

/** Resolve a texture file name across texture search paths. */
export function resolveTexture(source: string, searchPaths: string[]): string | null {
  for (const sp of searchPaths) {
    const c = path.join(sp, source);
    if (isFile(c)) return c;
  }
  // Case-insensitive fallback.
  const wanted = normalizeSlashes(source).toLowerCase();
  for (const sp of searchPaths) {
    if (!exists(sp)) continue;
    for (const f of cachedWalkFiles(sp)) {
      if (normalizeSlashes(f).toLowerCase().endsWith('/' + wanted) || normalizeSlashes(f).toLowerCase() === wanted) return f;
    }
  }
  return null;
}

export interface DependencyGraph {
  effects: string[];                // absolute paths of group's .fx files
  includes: string[];               // absolute paths (closure, sorted, no dupes)
  missingIncludes: { include: string; includer: string; line: number }[];
  textures: { source: string; resolved: string | null; referencedBy: string }[];
  modules: Map<string, FxModule>;
}

/**
 * Compute the full dependency closure of a shader group: every .fx file in the
 * group directory, the transitive #include closure, and every texture source
 * referenced by any module in that closure.
 */
export function buildDependencyGraph(group: GroupInfo, effectSearchPaths: string[], textureSearchPaths: string[]): DependencyGraph {
  const modules = new Map<string, FxModule>();
  const missingIncludes: { include: string; includer: string; line: number }[] = [];
  const includeClosure = new Set<string>();
  const closureDefines = new Map<string, string>();
  const queue: string[] = [...group.effectFiles];
  // Macro includes are deferred: their defining #define may live in another
  // include that is only discovered later in the walk. They are retried each
  // time the closure grows, until a fixpoint is reached.
  const pendingMacroIncludes: { file: string; macro: string; line: number; text: string }[] = [];

  for (const f of group.effectFiles) modules.set(f, parseFile(readFileText(f), f));

  const rebuildDefines = () => {
    for (const [file] of modules) {
      for (const [k, v] of collectDefines(readFileText(file))) {
        if (!closureDefines.has(k)) closureDefines.set(k, v);
      }
    }
  };

  const tryResolveInclude = (incPath: string, file: string, line: number): boolean => {
    const resolved = resolveInclude(incPath, path.dirname(file), effectSearchPaths);
    if (resolved === null) {
      if (!missingIncludes.some((m) => m.include === incPath && m.includer === file)) {
        missingIncludes.push({ include: incPath, includer: file, line });
      }
      return false;
    }
    if (includeClosure.has(resolved)) return true;
    includeClosure.add(resolved);
    if (!modules.has(resolved)) {
      modules.set(resolved, parseFile(readFileText(resolved), resolved));
      queue.push(resolved);
    }
    return true;
  };

  // Fixpoint walk: literal includes via BFS; macro includes are retried each
  // time the closure grows, because their defining #define may live in an
  // include that is only discovered later (and includes discovered through
  // macro resolution must themselves be walked).
  const drainQueue = () => {
    while (queue.length > 0) {
      const file = queue.shift()!;
      const mod = modules.get(file);
      if (!mod) continue;
      const fileText = readFileText(file);
      for (const inc of mod.includes ?? scanIncludes(stripComments(fileText))) {
        if (inc.macro) {
          if (!pendingMacroIncludes.some((p) => p.file === file && p.macro === inc.path && p.line === inc.line)) {
            pendingMacroIncludes.push({ file, macro: inc.path, line: inc.line, text: fileText });
          }
          continue;
        }
        tryResolveInclude(inc.path, file, inc.line);
      }
    }
  };

  drainQueue();
  for (let pass = 0; pass < 6 && pendingMacroIncludes.length > 0; pass++) {
    rebuildDefines();
    let progress = false;
    for (let i = pendingMacroIncludes.length - 1; i >= 0; i--) {
      const p = pendingMacroIncludes[i];
      const merged = new Map<string, string>([...closureDefines, ...collectDefines(p.text)]);
      const resolved = resolveDefine(p.macro, merged);
      const unq = unquoteString(resolved);
      const incPath = unq !== null ? unq : (resolved !== p.macro ? resolved : null);
      if (incPath !== null && tryResolveInclude(incPath, p.file, p.line)) {
        pendingMacroIncludes.splice(i, 1);
        progress = true;
      }
    }
    drainQueue();
    if (!progress && queue.length === 0) break;
  }
  // Whatever remains is genuinely unresolvable from source (e.g. defined only
  // via preset PreprocessorDefinitions) -- report honestly.
  for (const p of pendingMacroIncludes) {
    if (!missingIncludes.some((m) => m.include === `#${p.macro}` && m.includer === p.file)) {
      missingIncludes.push({ include: `#${p.macro} (unresolvable macro include; possibly defined via preset preprocessor definitions)`, includer: p.file, line: p.line });
    }
  }

  rebuildDefines();

  // Texture sources from every module in the closure (effects + includes).
  // Sources may be plain filenames, macro identifiers (e.g. `source =
  // LAYER_SOURCE`), or C-preprocessor-style concatenations of string literals
  // and macros (e.g. `source = "SHADERDECK/LUTs/" CUST_NEGATIVE_FILENAME`);
  // all shapes are resolved through the closure-wide #define table. Sources
  // that remain unresolvable are skipped rather than reported missing (they
  // cannot be judged from raw text).
  const textures: { source: string; resolved: string | null; referencedBy: string }[] = [];
  const seenTextureSources = new Set<string>();
  const resolveSourceName = (raw: string): string | null => resolveAnnotationString(raw, closureDefines);
  for (const [, mod] of modules) {
    for (const tex of mod.textures) {
      if (!tex.source) continue;
      const key = `${tex.source}::${mod.file}`;
      if (seenTextureSources.has(key)) continue;
      seenTextureSources.add(key);
      const resolvedSource = resolveSourceName(tex.source);
      if (resolvedSource === null) continue;
      textures.push({ source: resolvedSource, resolved: resolveTexture(resolvedSource, textureSearchPaths), referencedBy: mod.file });
    }
  }

  return {
    effects: [...group.effectFiles],
    includes: [...includeClosure].sort(),
    missingIncludes,
    textures,
    modules,
  };
}
