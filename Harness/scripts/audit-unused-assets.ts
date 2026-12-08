/**
 * audit-unused-assets.ts — one-shot tree audit (requirement 10 + 11 support).
 *
 * Reuses the harness's own FX parser and dependency resolution (fxlang.ts,
 * deps.ts, config.ts, sandbox.ts) so the results are exactly as authoritative
 * as the harness gates — no re-implementation, no textual false positives from
 * macros: texture `source =` annotations are resolved through each group's
 * closure-wide #define table, the same way `harness test` does it.
 *
 * Audits:
 *   A. unused-textures : files under Textures/ never referenced by any
 *                        production effect (also reports the fixture-only set
 *                        separately, for information).
 *   B. duplicate-textures: identical content (sha-256) under different paths.
 *   C. orphan-headers  : .fxh files under Shaders/ not in any production
 *                        group's #include closure (fixture-only or dead).
 *   D. technique-docs  : techniques missing ui_label / ui_tooltip.
 *
 * Read-only: writes nothing except stdout.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import * as crypto from 'node:crypto';
import * as os from 'node:os';
import { loadConfigs } from '../tools/harness/src/config.ts';
import { discoverGroups } from '../tools/harness/src/sandbox.ts';
import { buildDependencyGraph } from '../tools/harness/src/deps.ts';
import { walkFiles } from '../tools/harness/src/util.ts';

// Flag handling per the tooling conventions (docs/TOOLING-CONVENTIONS.md):
// unknown flags are a usage error (exit 2); --group limits the audit to one
// group. This is an informational audit (the audit-*.ts family), so it carries
// no --self-test suite and exits 0 even when findings are present — wiring it
// as a pass/fail gate is a deliberate, documented decision (see docs/CI.md).
// The former form read no argv at all, so an unknown flag silently ran the
// whole multi-minute tree audit.
let onlyGroup: string | null = null;
{
  const argv = process.argv.slice(2);
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--group') {
      if (i + 1 >= argv.length) {
        console.error("error: --group requires a name argument");
        console.error('usage: audit-unused-assets.ts [--group NAME]');
        process.exit(2);
      }
      onlyGroup = argv[++i];
    } else {
      console.error(`error: unknown argument '${argv[i]}'`);
      console.error('usage: audit-unused-assets.ts [--group NAME]');
      process.exit(2);
    }
  }
}

const cfg = loadConfigs(undefined);
const groups = discoverGroups(cfg);

// --- Collect production include closures + resolved textures -----------------
const productionTextures = new Set<string>(); // resolved absolute paths
const fixtureTextures = new Set<string>();
const productionIncludes = new Set<string>(); // resolved absolute .fxh paths
const perGroupOrphans = new Map<string, string[]>();

// Build every group's dependency graph exactly once and reuse it for every
// consumer below (the macro-expanded tier and the technique-documentation
// tier iterate every group regardless of --group, so graphs are deterministic
// per process and rebuilding them per loop only re-paid the walk). The
// production closure accumulation is intentionally TREE-WIDE even under
// --group: Audit C's label reads "not in any production include closure",
// and a header included by another group's effects is not an orphan - the
// former --group-scoped accumulation reported 250+ headers as orphans that
// were production includes of the groups the flag skipped. Only the
// per-group diagnostic (missing includes, the Bonus section) stays scoped
// to the audited group.
const graphByGroup = new Map<string, ReturnType<typeof buildDependencyGraph>>();
const graphFor = (g: (typeof groups)[number]) => {
  let graph = graphByGroup.get(g.name);
  if (graph === undefined) {
    graph = buildDependencyGraph(g, cfg.effectSearchPaths, cfg.textureSearchPaths);
    graphByGroup.set(g.name, graph);
  }
  return graph;
};

for (const g of groups) {
  const graph = graphFor(g);
  for (const inc of graph.includes) productionIncludes.add(inc);
  for (const tex of graph.textures) {
    if (tex.resolved) productionTextures.add(path.resolve(tex.resolved));
  }
  if (onlyGroup !== null && g.name !== onlyGroup) continue; // per-group diagnostics stay scoped
  if (graph.missingIncludes.length > 0) {
    perGroupOrphans.set(g.name, graph.missingIncludes.map((m) => `${m.include} <- ${path.basename(m.includer)}:${m.line}`));
  }
}

// Fixture/header-harness effects are scanned in the library tier below.

// --- A. texture classification (production / library / unreferenced) --------
const allTextureFiles = walkFiles(cfg.texturesRoot)
  .filter((f) => ['.png', '.bmp', '.tga', '.jpg', '.jpeg', '.dds', '.tif', '.tiff', '.cube'].includes(path.extname(f).toLowerCase()))
  .map((f) => path.resolve(f));

// --- B. duplicate texture content --------------------------------------------
const byHash = new Map<string, string[]>();
for (const t of allTextureFiles) {
  const h = crypto.createHash('sha256').update(fs.readFileSync(t)).digest('hex');
  const arr = byHash.get(h) ?? [];
  arr.push(t);
  byHash.set(h, arr);
}
const dupes = [...byHash.values()].filter((arr) => arr.length > 1);

// --- C. orphan headers --------------------------------------------------------
const allHeaders = walkFiles(cfg.shadersRoot).filter((f) => /\.fxh$/i.test(f)).map((f) => path.resolve(f));
const orphanHeaders = allHeaders.filter((h) => !productionIncludes.has(h));

// --- Library tier: textures referenced only by fixture-covered library headers
// (orphan .fxh) or by fixtures — legitimately kept assets. Raw-parse them with
// the (now string-aware) parser and resolve sources with a global #define map.
const { parseFile, collectDefines, resolveAnnotationString } = await import('../tools/harness/src/fxlang.ts');
const { resolveTexture } = await import('../tools/harness/src/deps.ts');
const { readFileText } = await import('../tools/harness/src/util.ts');
const globalDefines = new Map<string, string>();
for (const f of [...walkFiles(cfg.shadersRoot)]) {
  for (const [k, v] of collectDefines(readFileText(f))) {
    if (!globalDefines.has(k)) globalDefines.set(k, v);
  }
}
const libraryTextures = new Set<string>();
const unresolvedMacroSources: string[] = [];
const scanForTextures = (file: string) => {
  const mod = parseFile(readFileText(file), file);
  for (const tex of mod.textures) {
    if (!tex.source) continue;
    const resolved = resolveAnnotationString(tex.source, globalDefines);
    if (resolved === null) {
      unresolvedMacroSources.push(`${path.relative(cfg.codebaseRoot, file)}: ${tex.source}`);
      continue;
    }
    const hit = resolveTexture(resolved, [path.dirname(file), ...cfg.textureSearchPaths]);
    if (hit) libraryTextures.add(path.resolve(hit));
  }
};
for (const h of orphanHeaders) scanForTextures(h);
const fixtureFiles = walkFiles(cfg.fixturesDir).filter((f) => /\.fx$/i.test(f));
for (const f of fixtureFiles) scanForTextures(f);

// --- Production macro-expanded tier (authoritative, mirrors prepareSandbox) --
// Macro-generated texture declarations (e.g. SHADERDECK's `TEXTURE_SRC(...)`)
// are invisible to raw-text parsing; the sandbox's own enrichment preprocesses
// every effect with the vendored compiler and scans the expanded unit. The
// audit does the same so its "referenced" set matches what compiles actually
// receive. Preprocessed output goes under the OS temp dir (read-only audit
// otherwise).
const { defaultScenario, preprocessEffectFile } = await import('../tools/harness/src/compile.ts');
const scenario = defaultScenario(cfg, {});
const ppDir = fs.mkdtempSync(path.join(os.tmpdir(), 'audit-pp-'));
try {
  for (const g of groups) {
    const graph = graphFor(g);
    for (const effAbs of graph.effects) {
      const pp = await preprocessEffectFile(cfg, effAbs, [...cfg.effectSearchPaths, path.dirname(effAbs)], scenario, path.join(ppDir, 'unit.pp'));
      if (pp === null) continue; // compile problems are the compile gates' business
      const ppModule = parseFile(pp, '<audit-pp>');
      const ppDefines = collectDefines(pp);
      for (const tex of ppModule.textures) {
        if (!tex.source) continue;
        const concrete = resolveAnnotationString(tex.source, ppDefines);
        if (concrete === null) {
          const entry = `${path.relative(cfg.codebaseRoot, effAbs)}: ${tex.source}`;
          if (!unresolvedMacroSources.includes(entry)) unresolvedMacroSources.push(entry);
          continue;
        }
        const resolved = resolveTexture(concrete, cfg.textureSearchPaths);
        if (resolved) productionTextures.add(path.resolve(resolved));
      }
    }
  }
} finally {
  fs.rmSync(ppDir, { recursive: true, force: true });
}

// Classify every texture file.
const unreferenced: string[] = [];
for (const t of allTextureFiles) {
  if (productionTextures.has(t)) continue;
  if (libraryTextures.has(t)) continue;
  unreferenced.push(t);
}

// --- D. technique docs ---------------------------------------------------------
// Reuse the group modules' technique annotations via the harness parser.
const missingLabel: string[] = [];
const missingTooltip: string[] = [];
let techniqueCount = 0;
for (const g of groups) {
  const graph = graphFor(g);
  for (const [, mod] of graph.modules) {
    for (const tech of mod.techniques) {
      techniqueCount++;
      const label = tech.annotations['ui_label'];
      const tooltip = tech.annotations['ui_tooltip'];
      if (!label) missingLabel.push(`${g.name}: ${tech.name} (${path.basename(mod.file)})`);
      if (!tooltip) missingTooltip.push(`${g.name}: ${tech.name} (${path.basename(mod.file)})`);
    }
  }
}

// --- Report -------------------------------------------------------------------
// .cube files are LUT transport format, not a ReShade FX runtime texture
// format (the runtime loads png/jpg/bmp/tga/gif/dds only): every .cube is a
// catalog build input consumed by the efx_catalog tool (baked into
// generated/*.png panels that the generated catalog references) or an
// unreferenced transport copy. Their folder-vs-catalog sync is owned by the
// efx_catalog freshness gate, so Audit A classifies them separately instead
// of reporting them as unreferenced runtime assets (accuracy fix: they used
// to pollute the unreferenced bucket, e.g. the EchelonFX LUT sources).
const isCube = (f: string) => path.extname(f).toLowerCase() === '.cube';
const unreferencedCubes = unreferenced.filter(isCube);
const unreferencedRaster = unreferenced.filter((f) => !isCube(f));
console.log(`== Audit A: texture asset classification ==`);
console.log(`texture files: ${allTextureFiles.length}`);
console.log(`  referenced by production effects:        ${productionTextures.size}`);
console.log(`  referenced by library headers/fixtures:  ${[...libraryTextures].filter((t) => !productionTextures.has(t)).length}`);
console.log(`  unreferenced raster textures:            ${unreferencedRaster.length}`);
console.log(`  .cube LUT transport files (catalog build inputs, efx_catalog gate owns sync): ${unreferencedCubes.length}`);
if (unreferencedRaster.length === 0) {
  console.log(`unreferenced raster textures: none`);
} else {
  console.log(`unreferenced raster textures:`);
  for (const u of unreferencedRaster) console.log(`  ${path.relative(cfg.codebaseRoot, u)}`);
}
if (unreferencedCubes.length > 0) {
  console.log(`.cube transport files (each is a catalog tool input or an unreferenced transport copy):`);
  for (const u of unreferencedCubes) console.log(`  ${path.relative(cfg.codebaseRoot, u)}`);
}
if (unresolvedMacroSources.length > 0) {
  console.log(`(macro-mediated texture sources that could not be statically resolved: ${unresolvedMacroSources.length})`);
  for (const m of unresolvedMacroSources.slice(0, 20)) console.log(`  unresolved: ${m}`);
}

console.log(`\n== Audit B: duplicate texture content (sha-256) ==`);
if (dupes.length === 0) {
  console.log(`duplicates: 0 — all ${allTextureFiles.length} texture files have unique content`);
} else {
  console.log(`duplicate groups: ${dupes.length}`);
  for (const grp of dupes) {
    console.log(`  ${grp.map((p) => path.relative(cfg.codebaseRoot, p)).join('  ==  ')}`);
  }
}

console.log(`\n== Audit C: orphan headers (not in any production include closure) ==`);
console.log(`.fxh files: ${allHeaders.length}; in production closures: ${allHeaders.length - orphanHeaders.length}`);
if (orphanHeaders.length === 0) {
  console.log(`orphans: 0 — every header is included by at least one production effect`);
} else {
  console.log(`orphans (${orphanHeaders.length}):`);
  for (const h of orphanHeaders) console.log(`  ${path.relative(cfg.codebaseRoot, h)}`);
}

console.log(`\n== Audit D: technique documentation ==`);
console.log(`techniques parsed: ${techniqueCount}`);
console.log(`missing ui_label: ${missingLabel.length}`);
for (const m of missingLabel) console.log(`  ${m}`);
console.log(`missing ui_tooltip: ${missingTooltip.length}`);
for (const m of missingTooltip) console.log(`  ${m}`);

console.log(`\n== Bonus: groups with missing includes (dependency integrity${onlyGroup !== null ? `, scoped to ${onlyGroup}` : ''}) ==`);
const orphanGroups = [...perGroupOrphans.entries()].filter(([, v]) => v.length > 0);
if (orphanGroups.length === 0) {
  console.log(onlyGroup !== null
    ? `none — every #include resolves for the audited group`
    : `none — every #include resolves for every group`);
} else {
  for (const [g, list] of orphanGroups) {
    console.log(`  ${g}:`);
    for (const l of list) console.log(`    ${l}`);
  }
}

// Exit code: 0 (informational audit per docs/TOOLING-CONVENTIONS.md — the
// audit-*.ts family exits 0 even with findings; wiring this as a pass/fail
// gate is a deliberate, documented decision, see docs/CI.md). The per-category
// counts above are the triage signal; a non-zero exit here would miswire an
// informational inventory as a blocking gate. The former form fell off the
// end (exit 0); a half-finished Round-42 refactor briefly changed it to exit
// 1 on findings, which contradicted the family convention this audit belongs
// to.
process.exitCode = 0;
