/**
 * Command orchestration: prepare / validate / test / stress / benchmark /
 * report / promote / list / doctor / clean / selftest.
 *
 * Every command writes structured logs and (for pipeline commands) a full
 * JSON + Markdown report. Exit codes:
 *   0 pass, 1 failures, 2 usage, 3 environment (missing tools), 4 internal.
 */
import { execFile, execFileSync } from 'node:child_process';
import * as fs from 'node:fs';
import * as path from 'node:path';
import { UsageError } from './errors.ts';
import type { ResolvedConfig, AllowlistEntry } from './config.ts';
import {
  EXIT_ENVIRONMENT, EXIT_FAILURES, EXIT_INTERNAL, EXIT_OK, EXIT_USAGE,
  type CompileRun, type Finding, type GroupInfo, type PerfMetrics,
  type ReportRun, type RuntimeScenario, type SandboxManifest,
} from './types.ts';
import { Logger } from './log.ts';
import {
  copyFile, ensureDir, exists, humanBytes, isDir, isFile, makeRunId, normalizeSlashes, readFileText,
  readJson, sha256, timestamp, walkFiles, writeJson, writeText,
} from './util.ts';
import { computeUncoveredHeaders, discoverGroups, loadSandbox, prepareSandbox, pruneSandboxRuns, sandboxSearchPaths, type Sandbox } from './sandbox.ts';
import { autoCheckStatePath, autoUpdateEnabled, readUpstreamPin } from './updatedeps.ts';
import { buildDependencyGraph, resolveTexture } from './deps.ts';
import { LineMapper, parseFile, stripComments } from './fxlang.ts';
import { defaultScenario, isExpectedVersionGuardSkip, preprocessEffectFile, runCompile, scenariosFromStress } from './compile.ts';
import { aggregateSelectorPermutationResults, runSelectorPermutations } from './permutations.ts';
import type { SelectorPermutationResult } from './types.ts';
import { planCompileConcurrency, recordCompilerMemorySamples } from './resources.ts';
import { analyzeUnit, createAnalysisLexicalIndex, applyAllowlist, isCompileWarningAllowlisted } from './analyze/index.ts';
import { checkTextureCollisions, loadTextureDump, type TextureDecl } from './analyze/crossEffect.ts';
import { analyzeSemantics } from './analyze/semantics.ts';
import { analyzePerf } from './analyze/perf.ts';
import { PhaseProfiler } from './profiling.ts';
import { probeImageDims } from './image.ts';
import { extractPngColorMetadata, optimizePngLosslessly, restorePngColorMetadata } from './png-optimizer.ts';
import { compareImages } from './diff.ts';
import { compareMetrics, externalFrametimePolicyMatches, EXTERNAL_FRAMETIME_POLICY_VERSION, ingestFrametimes, metricSetOf, type BaselineCheck } from './metrics.ts';
import { evaluateGates } from './gates.ts';
import { renderMarkdownReport, writeReport } from './report.ts';
import { buildPromotionPackage } from './promote.ts';
import { detectEnvironment, cpuModel, resolveTool, toolName, probeExecutable, platformId, detectVulkanLoader } from './platform.ts';
import {
  assertMarkerNotBehind, bumpVersionMarker, getVersionMarkerState, CodebaseBehindError, syncVersionMarker,
} from './version.ts';
import {
  assertCodebaseFresh, createBackup, createGroupBackup, enforceRetention, latestBackup, listBackups, listGroupBackups,
  resolveBackupDir, restoreLatestBackup, restoreLatestGroupBackup, DEFAULT_KEEP_MAX,
} from './backup.ts';

export interface GlobalOptions {
  config?: string;
  json: boolean;
  strict: boolean;
  verbose: boolean;
  quiet: boolean;
  noColor: boolean;
  runId?: string;
  targets?: string[];
  colorSpaces?: string[];
  defines: Record<string, string>;
  tolerance?: string;
  allowlistPath?: string;
  force: boolean;
  apply: boolean;
  scenario?: string[];
  timeoutMs: number;
  concurrency: number;
  /** update-deps: report-only check (no apply). */
  checkOnly?: boolean;
  /** backup: retain optional lavapipe, vkexec, glslang and SPIR-V tools. */
  includeGpuRuntime?: boolean;
  /** test: also execute the configured stress scenario matrix in this pipeline. */
  includeStress?: boolean;
}

export interface PipelineResult {
  exitCode: number;
  runId: string;
  overall: ReportRun['overall'];
  reportPaths?: { historyDir: string; latestJson: string; latestMd: string };
}

// ---------------------------------------------------------------------------
// helpers

function sandboxEffects(sandbox: Sandbox): string[] {
  return walkFiles(sandbox.shadersRoot)
    .filter((f) => f.toLowerCase().endsWith('.fx'))
    .sort();
}

/** Run fn over items with bounded concurrency. */
async function mapLimit<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
  const results: R[] = new Array(items.length);
  let next = 0;
  const workers = Array.from({ length: Math.max(1, Math.min(limit, items.length)) }, async () => {
    while (next < items.length) {
      const idx = next++;
      results[idx] = await fn(items[idx]);
    }
  });
  await Promise.all(workers);
  return results;
}

function preprocessEffect(cfg: ResolvedConfig, sandbox: Sandbox, effectRel: string, scenario: RuntimeScenario, outDir: string): Promise<string | null> {
  const effAbs = path.join(sandbox.shadersRoot, effectRel);
  const includeDirs = [...sandboxSearchPaths(sandbox).effectSearchPaths, path.dirname(effAbs)];
  return preprocessEffectFile(cfg, effAbs, includeDirs, scenario, path.join(outDir, effectRel + '.pp'));
}

/**
 * Evaluate a deliberately small, side-effect-free subset of FX dimension expressions.
 * Unknown macros/functions fall back to the configured assumed dimension; never use
 * eval/Function, and never treat arbitrary shader text as executable JavaScript.
 */
export function resolveTextureDimensionExpression(
  expression: string | null | undefined,
  bufferWidth: number,
  bufferHeight: number,
  fallback: number,
): number {
  const source = expression?.trim();
  if (!source) return fallback;
  const tokenRx = /\s*(BUFFER_WIDTH|BUFFER_HEIGHT|0[xX][0-9a-fA-F]+|\d+(?:\.\d+)?|<<|>>|[()+\-*/%])/gy;
  const tokens: string[] = [];
  let pos = 0;
  while (pos < source.length) {
    tokenRx.lastIndex = pos;
    const match = tokenRx.exec(source);
    if (!match || match.index !== pos || tokens.length >= 64) return fallback;
    tokens.push(match[1]);
    pos = tokenRx.lastIndex;
  }
  if (tokens.length === 0) return fallback;
  let at = 0;
  const primary = (): number => {
    const token = tokens[at++];
    if (token === undefined) throw new Error('missing expression operand');
    if (token === '+') return primary();
    if (token === '-') return -primary();
    if (token === '(') {
      const value = shift();
      if (tokens[at++] !== ')') throw new Error('unclosed dimension expression');
      return value;
    }
    if (token === 'BUFFER_WIDTH') return bufferWidth;
    if (token === 'BUFFER_HEIGHT') return bufferHeight;
    if (/^0[xX]/.test(token) || /^\d/.test(token)) return Number(token);
    throw new Error('unsupported dimension token');
  };
  const multiplicative = (): number => {
    let value = primary();
    while (tokens[at] === '*' || tokens[at] === '/' || tokens[at] === '%') {
      const op = tokens[at++];
      const rhs = primary();
      if ((op === '/' || op === '%') && rhs === 0) throw new Error('division by zero');
      value = op === '*' ? value * rhs : op === '/' ? value / rhs : value % rhs;
    }
    return value;
  };
  const additive = (): number => {
    let value = multiplicative();
    while (tokens[at] === '+' || tokens[at] === '-') {
      const op = tokens[at++];
      const rhs = multiplicative();
      value = op === '+' ? value + rhs : value - rhs;
    }
    return value;
  };
  function shift(): number {
    let value = additive();
    while (tokens[at] === '<<' || tokens[at] === '>>') {
      const op = tokens[at++];
      const rhs = additive();
      if (!Number.isInteger(value) || !Number.isInteger(rhs) || rhs < 0 || rhs > 30) throw new Error('invalid bit shift');
      value = op === '<<' ? value * (2 ** rhs) : Math.floor(value / (2 ** rhs));
    }
    return value;
  }
  try {
    const value = shift();
    if (at !== tokens.length || !Number.isFinite(value) || value < 1 || value > 2_147_483_647) return fallback;
    return Math.max(1, Math.floor(value));
  } catch {
    return fallback;
  }
}

/**
 * Textures bound to a runtime-provided resource via a semantic
 * (`texture BackBufferTex : COLOR`, `: DEPTH`) never allocate effect-owned
 * memory: the ReShade runtime binds them to the existing back buffer /
 * depth-stencil instead of creating a new resource (ReShade effect
 * semantics, mirrored by the vendored compiler's codegen handling of the
 * COLOR/DEPTH semantic bases). Counting them as full 1080p RGBA8
 * allocations overstated group footprints by up to 50% once one-line
 * semantic declarations were harvested into the parsed module.
 */
export function isRuntimeProvidedTexture(semantic: string | null | undefined): boolean {
  return Boolean(semantic && semantic.trim().length > 0);
}

/** Byte allocation for one resolved texture (mip chains count as +33%, matching the historical model). */
export function textureAllocationBytes(
  w: number, h: number, d: number,
  format: string | null | undefined,
  mipLevels: number | null,
  bytesPerPixelByFormat: Record<string, number>,
): number {
  const bytes = bytesPerPixelByFormat[(format ?? 'RGBA8').toUpperCase()] ?? 4;
  const mips = mipLevels && mipLevels > 1 ? 1.33 : 1;
  return Math.round(w * h * d * bytes * mips);
}

function textureFootprint(cfg: ResolvedConfig, sandbox: Sandbox, modules: Map<string, ReturnType<typeof parseFile>>): number {
  const bpf = cfg.config.performance.bytesPerPixelByFormat;
  const assumedWidth = cfg.config.performance.assumedBufferWidth;
  const assumedHeight = cfg.config.performance.assumedBufferHeight;
  const textureSearchPaths = sandboxSearchPaths(sandbox).textureSearchPaths;
  let total = 0;
  for (const [, mod] of modules) {
    for (const tex of mod.textures) {
      if (isRuntimeProvidedTexture(tex.semantic)) continue;
      const hasDeclaredWidth = tex.width !== null || Boolean(tex.widthExpression?.trim());
      const hasDeclaredHeight = tex.height !== null || Boolean(tex.heightExpression?.trim());
      let w = tex.width ?? resolveTextureDimensionExpression(tex.widthExpression, assumedWidth, assumedHeight, assumedWidth);
      let h = tex.height ?? resolveTextureDimensionExpression(tex.heightExpression, assumedWidth, assumedHeight, assumedHeight);
      let d = 1;
      if (tex.dims.toUpperCase() === '3D') {
        d = tex.depth ?? resolveTextureDimensionExpression(tex.depthExpression, assumedWidth, assumedHeight, 1);
      }
      // Image dimensions are used only when the effect did not declare a target
      // dimension; explicit Width/Height values are authoritative because ReShade
      // resizes source assets to the texture descriptor.
      if (tex.source) {
        const resolved = resolveTexture(tex.source, textureSearchPaths);
        if (resolved) {
          const dims = probeImageDims(fs.readFileSync(resolved), resolved);
          if (dims) {
            if (!hasDeclaredWidth) w = dims[0];
            if (!hasDeclaredHeight) h = dims[1];
          }
        }
      }
      const bytes = textureAllocationBytes(w, h, d, tex.format, tex.mipLevels, bpf);
      total += bytes;
    }
  }
  return total;
}

// ---------------------------------------------------------------------------
// the pipeline

export interface PipelineOptions {
  command: string;
  goldens: boolean;
  stress: boolean;
  benchmark: boolean;
  visual: boolean;
  permutations: boolean;
}

// ---------------------------------------------------------------------------
// EchelonFX asset-catalog freshness gates. ReShade FX cannot enumerate files at
// runtime, so the .cube and lens-dirt .png detection mechanisms are the catalog
// generators: each discovers every direct-child source file in its input folder
// the per-file textures and the two generated catalog headers. validate
// EchelonFX runs it automatically: a stale catalog (new/changed/removed source
// files) is regenerated in place so the selection menus pick the files up
// without a manual step; a tool failure is a hard environment error (never a
// silent skip).
//
// The tool is the dependency-free C program qa/integrations/reshade/tools/native/
// efx_catalog/efx_catalog.c (the former Python generators and their
// generated-JSON side-cars are retired). The tool source lives only in the
// harness; its generated catalogs ship in Shaders/EchelonFX. The gate
// resolves a prebuilt binary from the known locations and otherwise builds
// it with any available C compiler.
// ---------------------------------------------------------------------------
interface EchelonfxCatalogGateOptions {
  label: string;
  inputDescription: string;
}

function expectedEfxToolVersions(cfg: ResolvedConfig): { catalog: number; resizer: number } {
  const metadataPath = path.join(cfg.codebaseRoot, 'Shaders', 'EchelonFX', 'effect-catalog.json');
  try {
    const metadata = readJson<{
      catalogTool?: {
        toolVersion?: number;
        textureResizerToolVersion?: number;
        portableTextureResizer?: { binaryToolVersion?: number };
        validatedHarnessBuilds?: { textureResizer?: { toolVersion?: number } };
      };
    }>(metadataPath);
    return {
      catalog: metadata.catalogTool?.toolVersion ?? 17,
      // The native source version is authoritative. The portable binary pin
      // is the next-best source for older manifests; validated harness builds
      // remain the final compatibility fallback for pre-v3 metadata.
      resizer: metadata.catalogTool?.textureResizerToolVersion
        ?? metadata.catalogTool?.portableTextureResizer?.binaryToolVersion
        ?? metadata.catalogTool?.validatedHarnessBuilds?.textureResizer?.toolVersion
        ?? 3,
    };
  } catch {
    // Keep the current native source contract explicit when metadata is absent.
    return { catalog: 17, resizer: 3 };
  }
}

function reportsToolVersion(binary: string, name: string, version: number): boolean {
  return isFile(binary) && probeExecutable(binary, ['--version']) === `${name} ${version}`;
}

// A same-version source edit (a banner or format change without a version
// bump) leaves a version-matching binary that still generates the previous
// output. Treat any source newer than the binary as stale so it is rebuilt.
function toolSourcesNewerThan(binary: string, sources: string[]): boolean {
  let binaryMtime: number;
  try { binaryMtime = fs.statSync(binary).mtimeMs; } catch { return true; }
  return sources.some((source) => {
    try { return fs.statSync(source).mtimeMs > binaryMtime; } catch { return false; }
  });
}

function resolveCatalogTool(cfg: ResolvedConfig, logger: Logger): string {
  const versions = expectedEfxToolVersions(cfg);
  const override = process.env.HARNESS_CATALOG_TOOL;
  if (override) {
    const resolvedOverride = resolveTool(cfg.root, 'efx_catalog');
    if (!resolvedOverride) throw new Error(`HARNESS_CATALOG_TOOL could not be resolved: ${override}`);
    logger.info(`using explicitly configured catalog tool -> ${resolvedOverride}`);
    return resolvedOverride;
  }

  // Always execute the QA integration platform build, not an older portable PE that
  // happens to exist in Shaders/EchelonFX/Tools. The source version is the
  // contract; stale binaries are rebuilt before use.
  const outDir = path.join(cfg.root, 'tools', 'bin', `${process.platform}-${process.arch}`);
  const out = path.join(outDir, toolName('efx_catalog'));
  const resizeOut = path.join(outDir, toolName('efx_texresize'));
  fs.mkdirSync(outDir, { recursive: true });

  const catalogSource = path.join(cfg.root, 'tools', 'native', 'efx_catalog', 'efx_catalog.c');
  const resizeSource = path.join(cfg.root, 'tools', 'native', 'efx_texresize', 'efx_texresize.c');
  if (reportsToolVersion(out, 'efx_catalog', versions.catalog) &&
      reportsToolVersion(resizeOut, 'efx_texresize', versions.resizer) &&
      !toolSourcesNewerThan(out, [catalogSource]) &&
      !toolSourcesNewerThan(resizeOut, [resizeSource])) {
    return out;
  }
  if (isFile(out) || isFile(resizeOut))
    logger.info('EchelonFX tools are missing or older than their sources; building them');

  if (process.platform === 'win32') {
    const buildCmd = path.join(cfg.root, 'tools', 'native', 'efx_catalog', 'build.cmd');
    if (!isFile(buildCmd)) throw new Error(`efx_catalog build script missing: ${buildCmd}`);
    execFileSync('cmd.exe', ['/d', '/c', buildCmd], {
      stdio: 'pipe', timeout: 180_000, cwd: path.dirname(buildCmd),
    });
    if (!reportsToolVersion(out, 'efx_catalog', versions.catalog)) {
      throw new Error(`Windows build did not produce efx_catalog ${versions.catalog} at ${out}`);
    }
    if (!reportsToolVersion(resizeOut, 'efx_texresize', versions.resizer)) {
      throw new Error(`Windows build did not produce efx_texresize ${versions.resizer} beside the catalog tool`);
    }
    logger.info(`built current Windows EchelonFX tools -> ${outDir}`);
    return out;
  }

  if (!isFile(catalogSource) || !isFile(resizeSource)) {
    throw new Error('efx_catalog.c or efx_texresize.c source is missing from qa/integrations/reshade/tools/native');
  }
  let built = false;
  for (const compiler of ['cc', 'gcc', 'clang']) {
    try {
      execFileSync(compiler, ['-std=c99', '-O2', '-Wall', '-Wextra', '-D_DEFAULT_SOURCE',
        '-Wno-format-truncation', '-o', out, catalogSource], { stdio: 'pipe', timeout: 120_000 });
      execFileSync(compiler, ['-std=c99', '-O2', '-Wall', '-Wextra', '-D_DEFAULT_SOURCE',
        '-Wno-format-truncation', '-ffp-contract=off', '-o', resizeOut, resizeSource, '-lm'],
      { stdio: 'pipe', timeout: 120_000 });
      built = true;
      logger.info(`built current EchelonFX tools with ${compiler} -> ${outDir}`);
      break;
    } catch {
      // Try the next supported C compiler; partial outputs are rejected below.
    }
  }
  if (!built || !reportsToolVersion(out, 'efx_catalog', versions.catalog) ||
      !reportsToolVersion(resizeOut, 'efx_texresize', versions.resizer)) {
    throw new Error('could not build the current efx_catalog / efx_texresize tool pair');
  }
  return out;
}

interface CapturedPngSource {
  metadataChunks: Buffer[];
  sha256: string;
  bytes: number;
}

/** Preserve color interpretation across efx_texresize, whose native encoder
 * writes fresh IHDR/IDAT/IEND chunks. The lossless optimizer then re-encodes
 * only IDAT and verifies exact decoded samples plus every non-IDAT chunk. */
function captureLensDirtPngSources(dir: string): Map<string, CapturedPngSource> {
  const captured = new Map<string, CapturedPngSource>();
  if (!isDir(dir)) return captured;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (!entry.isFile() || !entry.name.toLowerCase().endsWith('.png')) continue;
    const full = path.join(dir, entry.name);
    const bytes = fs.readFileSync(full);
    captured.set(entry.name.toLowerCase(), {
      metadataChunks: extractPngColorMetadata(bytes),
      sha256: sha256(bytes),
      bytes: bytes.length,
    });
  }
  return captured;
}

function optimizeResizedLensDirtPngs(
  cfg: ResolvedConfig,
  captured: Map<string, CapturedPngSource>,
  logger: Logger,
): { optimized: number; metadataRestored: number; savedBytes: number; manifestUpdated: number } {
  const dir = path.join(cfg.texturesRoot, 'EchelonFX', 'LensDirt');
  if (!isDir(dir)) return { optimized: 0, metadataRestored: 0, savedBytes: 0, manifestUpdated: 0 };
  const manifestPath = path.join(cfg.root, 'config', 'png-optimization-manifest.json');
  type ManifestEntry = {
    path: string; originalSha256: string; optimizedSha256: string; pixelSha256: string; metadataSha256: string;
    originalBytes: number; optimizedBytes: number; width: number; height: number; bitDepth: number;
    colorType: number; hasAlpha: boolean; optimizer: 'harness-zlib' | 'native-catalog'; verified: true;
  };
  type PngManifest = { version: number; algorithm: string; entries: ManifestEntry[] };
  let manifest: PngManifest | null = null;
  if (isFile(manifestPath)) {
    manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8')) as PngManifest;
  }
  let optimized = 0, metadataRestored = 0, savedBytes = 0, manifestUpdated = 0;
  let manifestChanged = false;
  const byPath = new Map((manifest?.entries ?? []).map((entry) => [entry.path, entry]));
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (!entry.isFile() || !entry.name.toLowerCase().endsWith('.png')) continue;
    const full = path.join(dir, entry.name);
    const before = fs.readFileSync(full);
    const source = captured.get(entry.name.toLowerCase());
    const restored = restorePngColorMetadata(before, source?.metadataChunks ?? []);
    const result = optimizePngLosslessly(restored.data);
    // A valid but unsupported PNG layout is retained unchanged by the
    // optimizer; malformed data is a hard error after the native decoder ran.
    if (!result.width || !result.height) {
      // The optimizer intentionally declines layouts outside its supported
      // still-PNG subset (for example Adam7). The native tool has already
      // parsed/resized the file, and the metadata scanner validated all chunk
      // CRCs; keep the valid output rather than forcing a lossy conversion.
      if (result.reason.startsWith('left unchanged:')) {
        const fallbackDims = probeImageDims(restored.data, full);
        if (!fallbackDims) throw new Error(`${entry.name}: post-resize PNG could not be verified (${result.reason})`);
      } else {
        throw new Error(`${entry.name}: post-resize PNG dimensions could not be verified (${result.reason})`);
      }
    }
    const finalBytes = result.data;
    if (!finalBytes.equals(before)) {
      const stat = fs.statSync(full);
      const temp = `${full}.harness-pngopt-${process.pid}.tmp`;
      try {
        fs.writeFileSync(temp, finalBytes, { mode: stat.mode });
        fs.chmodSync(temp, stat.mode);
        fs.renameSync(temp, full);
      } finally {
        try { fs.rmSync(temp, { force: true }); } catch { /* best-effort temp cleanup */ }
      }
    }
    if (result.changed) optimized++;
    if (restored.changed) metadataRestored++;
    savedBytes += before.length - finalBytes.length;

    const relative = path.relative(cfg.codebaseRoot, full).split(path.sep).join('/');
    const prior = byPath.get(relative);
    if (prior && result.pixelSha256 && result.metadataSha256 && result.width !== undefined && result.height !== undefined
        && result.bitDepth !== undefined && result.colorType !== undefined) {
      const sourceSha = source?.sha256 ?? sha256(before);
      const priorStillApplies = prior.pixelSha256 === result.pixelSha256
        && prior.metadataSha256 === result.metadataSha256 && prior.width === result.width && prior.height === result.height
        && prior.bitDepth === result.bitDepth && prior.colorType === result.colorType;
      const next: ManifestEntry = {
        ...prior,
        originalSha256: priorStillApplies ? prior.originalSha256 : sourceSha,
        originalBytes: priorStillApplies ? prior.originalBytes : (source?.bytes ?? before.length),
        optimizedSha256: sha256(finalBytes),
        pixelSha256: result.pixelSha256,
        metadataSha256: result.metadataSha256,
        optimizedBytes: finalBytes.length,
        width: result.width,
        height: result.height,
        bitDepth: result.bitDepth,
        colorType: result.colorType,
        hasAlpha: result.hasAlpha === true,
        optimizer: 'harness-zlib',
        verified: true,
      };
      if (JSON.stringify(next) !== JSON.stringify(prior)) {
        Object.assign(prior, next);
        manifestChanged = true;
        manifestUpdated++;
      }
    }
  }
  if (manifest && manifestChanged) {
    const temp = `${manifestPath}.${process.pid}.tmp`;
    try {
      fs.writeFileSync(temp, `${JSON.stringify(manifest, null, 2)}\n`);
      fs.renameSync(temp, manifestPath);
    } finally {
      try { fs.rmSync(temp, { force: true }); } catch { /* best-effort temp cleanup */ }
    }
  }
  logger.info(`LensDirt post-resize PNG pass: ${optimized} recompressed, ${metadataRestored} color-profile restores, ${savedBytes >= 0 ? 'saved' : 'added'} ${humanBytes(Math.abs(savedBytes))}; updated ${manifestUpdated} manifest entries`);
  return { optimized, metadataRestored, savedBytes, manifestUpdated };
}

/** Refresh manifest provenance for catalog-generated LUT panels. Their
 * native PNG bytes are hashed by efx_catalog before the LUT header is written;
 * the Harness records those exact bytes but must not rewrite them with its
 * separate zlib encoder. */
function refreshCatalogLutPngManifest(cfg: ResolvedConfig, logger: Logger): number {
  const lutDir = path.join(cfg.texturesRoot, 'EchelonFX', 'LUTs');
  const manifestPath = path.join(cfg.root, 'config', 'png-optimization-manifest.json');
  if (!isDir(lutDir) || !isFile(manifestPath)) return 0;
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8')) as {
    version: number; algorithm: string; entries: Array<{
      path: string; originalSha256: string; optimizedSha256: string; pixelSha256: string; metadataSha256: string;
      originalBytes: number; optimizedBytes: number; width: number; height: number; bitDepth: number;
      colorType: number; hasAlpha: boolean; optimizer: 'harness-zlib' | 'native-catalog'; verified: true;
    }>;
  };
  if (manifest.version !== 2 || manifest.algorithm !== 'native-catalog-rgba8+row-filter+deflate-level-9')
    throw new Error('PNG optimization manifest schema is outdated; run optimize-png-assets.ts --apply');
  const byPath = new Map(manifest.entries.map((entry) => [entry.path, entry]));
  let updated = 0;
  for (const cube of fs.readdirSync(lutDir, { withFileTypes: true })) {
    if (!cube.isFile() || !cube.name.toLowerCase().endsWith('.cube')) continue;
    const pngName = `${path.basename(cube.name, path.extname(cube.name))}.png`;
    const pngPath = path.join(lutDir, pngName);
    if (!isFile(pngPath)) continue;
    const bytes = fs.readFileSync(pngPath);
    const result = optimizePngLosslessly(bytes);
    if (!result.pixelSha256 || !result.metadataSha256 || result.width === undefined || result.height === undefined
        || result.bitDepth === undefined || result.colorType === undefined) {
      throw new Error(`${pngName}: generated LUT panel failed PNG sample/metadata validation (${result.reason})`);
    }
    const relative = path.relative(cfg.codebaseRoot, pngPath).split(path.sep).join('/');
    const prior = byPath.get(relative);
    const sameSamples = prior?.pixelSha256 === result.pixelSha256 && prior?.metadataSha256 === result.metadataSha256
      && prior?.width === result.width && prior?.height === result.height && prior?.bitDepth === result.bitDepth
      && prior?.colorType === result.colorType;
    const next = {
      path: relative,
      originalSha256: sameSamples ? prior.originalSha256 : sha256(bytes),
      optimizedSha256: sha256(bytes),
      pixelSha256: result.pixelSha256,
      metadataSha256: result.metadataSha256,
      originalBytes: sameSamples ? prior.originalBytes : bytes.length,
      optimizedBytes: bytes.length,
      width: result.width,
      height: result.height,
      bitDepth: result.bitDepth,
      colorType: result.colorType,
      hasAlpha: result.hasAlpha === true,
      optimizer: 'native-catalog' as const,
      verified: true as const,
    };
    if (prior) {
      if (JSON.stringify(prior) !== JSON.stringify(next)) {
        Object.assign(prior, next);
        updated++;
      }
    } else {
      manifest.entries.push(next);
      byPath.set(relative, next);
      updated++;
    }
  }
  if (updated) {
    const temp = `${manifestPath}.${process.pid}.tmp`;
    try {
      fs.writeFileSync(temp, `${JSON.stringify(manifest, null, 2)}\n`);
      fs.renameSync(temp, manifestPath);
    } finally {
      try { fs.rmSync(temp, { force: true }); } catch { /* best-effort temp cleanup */ }
    }
  }
  if (updated) logger.info(`LUT PNG manifest: refreshed ${updated} native catalog panel record(s)`);
  return updated;
}

async function runEchelonfxCatalogGate(cfg: ResolvedConfig, logger: Logger, opts: EchelonfxCatalogGateOptions): Promise<void> {
  const tool = resolveCatalogTool(cfg, logger);
  const run = (args: string[]): Promise<{ code: number; stdout: string }> => new Promise((resolve, reject) => {
    execFile(tool, ['--root', cfg.codebaseRoot, ...args], { timeout: 120_000, maxBuffer: 16 * 1024 * 1024, cwd: cfg.codebaseRoot }, (err, stdout) => {
      const code = err ? Number((err as NodeJS.ErrnoException & { code?: unknown }).code ?? 0) : 0;
      // Exit 1 = STALE: a detection result, not a crash (the stale ->
      // regenerate branch below depends on it). Anything else rejects.
      if (err && code !== 1) {
        reject(err);
        return;
      }
      resolve({ code: err ? 1 : 0, stdout: String(stdout) });
    });
  });
  const summarize = (output: string): string => {
    try {
      const parsed = JSON.parse(output.trim().split('\n').filter(Boolean).pop() ?? '{}') as Record<string, unknown>;
      return `dirt ${parsed.dirtVariants} variants, ${parsed.lutEntries} LUT entries (${parsed.customLuts} custom)`;
    } catch {
      return 'regenerated';
    }
  };
  const check = await run(['--check']);
  if (check.code === 0) {
    refreshCatalogLutPngManifest(cfg, logger);
    logger.info(`${opts.label}: in sync with ${opts.inputDescription}`);
    return;
  }
  // Capture color chunks before the native resizer reconstructs its PNGs.
  // The capture is filename-based because the catalog operates on direct
  // children only, exactly matching efx_texresize's non-recursive contract.
  const lensDirtDir = path.join(cfg.texturesRoot, 'EchelonFX', 'LensDirt');
  const capturedPngs = captureLensDirtPngSources(lensDirtDir);
  const regen = await run([]);
  const summary = summarize(regen.stdout);
  const post = optimizeResizedLensDirtPngs(cfg, capturedPngs, logger);
  // efx_catalog embeds each dirt PNG's SHA-256 in the generated header. The
  // lossless pass changes only the PNG byte stream (not samples), so rerun the
  // generator once to refresh provenance against the final optimized bytes.
  if (post.optimized > 0 || post.metadataRestored > 0 || post.manifestUpdated > 0) {
    await run([]);
  }
  refreshCatalogLutPngManifest(cfg, logger);
  const verify = await run(['--check']);
  if (verify.code !== 0) {
    throw new Error(`${opts.label} regenerated from ${opts.inputDescription} but is still stale - the tool produced inconsistent outputs`);
  }
  logger.warn(`${opts.label} was stale; regenerated from ${opts.inputDescription} (${summary}) - reload effects in ReShade to pick up the new selection`);
}

export async function runPipeline(
  cfg: ResolvedConfig,
  logger: Logger,
  group: GroupInfo,
  opts: GlobalOptions,
  pipe: PipelineOptions,
): Promise<PipelineResult> {
  if (!isFile(cfg.fxcPath)) {
    logger.error(`reshade-fxc is not available at ${cfg.fxcPath}. Build it first: qa/integrations/reshade/tools/native/reshade-fxc/build.sh (or build.ps1).`);
    return { exitCode: EXIT_ENVIRONMENT, runId: '', overall: 'fail' };
  }
  const startedAt = timestamp();
  const runId = opts.runId ?? makeRunId(group.name);
  const analyzerProfiler = new PhaseProfiler();

  // --- 0a. target validation (before ANY side effect) -----------------------
  // An unknown --target is a usage error (exit 2): it must abort before the
  // catalog gates or sandbox preparation touch the tree, so the failed
  // invocation leaves no run directories behind.
  const { names: targetNames, unknown: unknownTargets } = resolvePipelineTargets(cfg, opts.targets);
  if (unknownTargets.length > 0) {
    logger.error(`Unknown targets: ${unknownTargets.join(', ')} (known: ${Object.keys(cfg.targets.targets).join(', ')})`);
    return { exitCode: EXIT_USAGE, runId, overall: 'fail' };
  }

  // --- 0b. group-specific source gates -------------------------------------
  if (group.name === 'EchelonFX') {
    try {
      logger.step('EchelonFX catalog freshness (LensDirt .png + LUTs .cube/.png discovery via efx_catalog)');
      await runEchelonfxCatalogGate(cfg, logger, {
        label: 'EchelonFX catalog',
        inputDescription: 'Textures/EchelonFX/LensDirt/*.png + Textures/EchelonFX/LUTs/*.cube and *.png',
      });
    } catch (err) {
      logger.error(`EchelonFX asset catalog gate failed: ${err instanceof Error ? err.message : String(err)}`);
      return { exitCode: EXIT_ENVIRONMENT, runId, overall: 'fail' };
    }
  }

  // --- 1. sandbox ----------------------------------------------------------
  logger.step(`Preparing sandbox for group '${group.name}' (run ${runId})`);
  let sandbox = loadSandbox(cfg, runId);
  if (!sandbox) sandbox = await prepareSandbox(cfg, group, runId, { defines: opts.defines });
  const effects = sandboxEffects(sandbox);
  const harnessEffectCount = effects.filter((f) => path.relative(sandbox.shadersRoot, f).split(path.sep)[0] === '_harness').length;
  logger.info(`Sandbox: ${effects.length} effect file(s)${harnessEffectCount > 0 ? ` (${harnessEffectCount} header-harness fixture(s))` : ''}, manifest at ${path.join(sandbox.root, 'manifest.json')}`);

  // Sandbox dependency graph (existence validation inside the sandbox).
  const sandboxGroup: GroupInfo = {
    name: group.name,
    dir: sandbox.shadersRoot,
    effectFiles: effects,
    presetFiles: [],
  };
  const searchPaths = sandboxSearchPaths(sandbox);
  const graph = buildDependencyGraph(sandboxGroup, searchPaths.effectSearchPaths, searchPaths.textureSearchPaths);
  const missingIncludes = graph.missingIncludes.map((m) => `${m.include} (from ${path.relative(sandbox.shadersRoot, m.includer)}:${m.line})`);
  const missingTextures = graph.textures.filter((t) => !t.resolved).map((t) => `${t.source} (from ${path.relative(sandbox.shadersRoot, t.referencedBy)})`);
  if (missingIncludes.length > 0) logger.warn(`Missing includes: ${missingIncludes.join('; ')}`);
  if (missingTextures.length > 0) logger.warn(`Missing textures: ${missingTextures.join('; ')}`);

  // --- 2. compile matrix ---------------------------------------------------
  logger.step('Compile matrix');
  const concurrencyPlan = planCompileConcurrency(cfg.reportsDir, opts.concurrency);
  const compileConcurrency = concurrencyPlan.selected;
  logger.info(`Compiler concurrency: ${compileConcurrency}/${concurrencyPlan.requested} (memory budget ${humanBytes(concurrencyPlan.budgetBytes)}, estimated worker ${humanBytes(concurrencyPlan.estimatedWorkerBytes)}, ${concurrencyPlan.estimateSource})`);
  const compilerOutDir = path.join(cfg.artifactsDir, 'compiler-output', runId);
  const baseScenario: RuntimeScenario = { ...defaultScenario(cfg), defines: { ...(opts.defines ?? {}) } };
  const requests = effects.flatMap((effAbs) => {
    const rel = path.relative(sandbox.shadersRoot, effAbs);
    return targetNames.map((tn) => ({
      sandboxShadersRoot: sandbox!.shadersRoot,
      effectFile: rel,
      includePaths: searchPaths.effectSearchPaths,
      targetName: tn,
      target: cfg.targets.targets[tn],
      scenario: baseScenario,
      scenarioName: 'default',
      compilerOutputDir: compilerOutDir,
      timeoutMs: opts.timeoutMs,
    }));
  });
  const t0 = Date.now();
  const compileRuns: CompileRun[] = await mapLimit(requests, compileConcurrency, (req) => runCompile(cfg, req));
  const compileMs = Date.now() - t0;
  const memorySamples = recordCompilerMemorySamples(cfg.reportsDir, compileRuns);
  if (memorySamples > 0) logger.info(`Compiler memory profile: sampled peak RSS for ${memorySamples}/${compileRuns.length} compiler processes`);
  const failedRequired = [...new Set(compileRuns.filter((r) => !r.ok && cfg.targets.targets[r.target]?.required).map((r) => r.target))];
  const failedInformational = [...new Set(compileRuns.filter((r) => !r.ok && !cfg.targets.targets[r.target]?.required).map((r) => r.target))];
  const allWarnings = compileRuns.flatMap((r) => r.diagnostics.filter((d) => d.severity === 'warning').map((d) => ({ ...d, target: r.target, effect: r.effect })));
  logger.info(`Compiled ${compileRuns.length} combinations in ${compileMs} ms - required failed: ${failedRequired.length === 0 ? 'none' : failedRequired.join(',')}; informational failed: ${failedInformational.length === 0 ? 'none' : failedInformational.join(',')}; warnings: ${allWarnings.length}`);

  // --- 2b. generated selector permutations ---------------------------------
  let selectorPermutations: SelectorPermutationResult | null = null;
  if (pipe.permutations) {
    logger.step('Selector permutations (quality and implementation combo defaults)');
    const preferredTargetName = targetNames.find((tn) => cfg.targets.targets[tn].required) ?? targetNames[0];
    // EchelonFX supports several materially different shader backends. Compile
    // the same generated selector/quality cases on every selected target so
    // optional targets receive the same permutation coverage as D3D11.
    // Other shader groups retain their established representative-target lane.
    const permutationTargetNames = group.name === 'EchelonFX'
      ? targetNames
      : (preferredTargetName ? [preferredTargetName] : []);
    if (permutationTargetNames.length > 0) {
      const targetResults = [];
      for (const targetName of permutationTargetNames) {
        const target = cfg.targets.targets[targetName];
        targetResults.push(await runSelectorPermutations(cfg, {
          sandboxShadersRoot: sandbox.shadersRoot,
          effects,
          includePaths: searchPaths.effectSearchPaths,
          targetName,
          target,
          scenario: baseScenario,
          compilerOutputDir: compilerOutDir,
          timeoutMs: opts.timeoutMs,
          concurrency: compileConcurrency,
          // The EchelonFX Framework exposes this fallback as a compile-time
          // quality tier. Other shader groups retain selector-only coverage.
          ...(group.name === 'EchelonFX' ? {
            qualityDefine: {
              name: 'EFX_KERNEL_QUALITY',
              levels: [
                { value: 0, label: 'Performance' },
                { value: 1, label: 'Balanced' },
                { value: 2, label: 'Quality' },
                { value: 3, label: 'Ultra' },
              ],
              globalItemLabel: 'Global',
            },
          } : {}),
        }));
      }
      selectorPermutations = aggregateSelectorPermutationResults(targetResults);
      logger.info(
        `Generated selector/quality permutations: ${selectorPermutations.passed}/${selectorPermutations.total} compiled across ${selectorPermutations.targets.length} targets; required ${selectorPermutations.requiredPassed}/${selectorPermutations.requiredTotal}; required failures ${selectorPermutations.failures.length}; informational failures ${selectorPermutations.informationalFailures.length}`,
      );
      for (const targetResult of selectorPermutations.targetResults) {
        logger.info(`  ${targetResult.targetName} (${targetResult.required ? 'required' : 'informational'}): ${targetResult.passed}/${targetResult.total} generated cases passed; failures: ${targetResult.failures.length}`);
      }
      for (const failure of selectorPermutations.failures.slice(0, 10)) logger.warn(`Required generated permutation failed: ${failure}`);
      for (const failure of selectorPermutations.informationalFailures.slice(0, 10))
        logger.info(`Informational target permutation failure: ${failure}`);
    } else {
      logger.warn('Selector permutations skipped: no compile target resolved');
    }
  }

  // --- 3. static analysis ---------------------------------------------------
  logger.step('Static analysis (numerics, portability, semantics, perf model)');
  const preprocessedDir = path.join(cfg.sandboxDir, 'output', runId, 'preprocessed');
  ensureDir(preprocessedDir);
  const findings: Finding[] = [];
  let perf: PerfMetrics | null = null;
  const sandboxModules = new Map(graph.modules);
  for (const effAbs of effects) {
    const rel = path.relative(sandbox.shadersRoot, effAbs);
    const pp = await analyzerProfiler.measureAsync('preprocess-effect', () => preprocessEffect(cfg, sandbox, rel, baseScenario, preprocessedDir));
    if (pp === null) {
      logger.warn(`preprocessing failed for ${rel} (see compile diagnostics)`);
      continue;
    }
    const mapper = new LineMapper(pp);
    // One filtered token and source-position index is shared across every
    // analyzer operating on this translation unit (including semantic/perf).
    const lexicalIndex = analyzerProfiler.measure('lexical-index', () => createAnalysisLexicalIndex(pp));
    findings.push(...analyzeUnit({ unitName: rel, preprocessed: pp, scenario: baseScenario, scenarioName: 'default', lexicalIndex, profiler: analyzerProfiler })
      .map((f) => ({ ...f, file: relativizeSandbox(f.file, sandbox) })));
    // Semantics on the PREPROCESSED unit: macro-expanded annotations, formats,
    // sources and pass states are concrete here, so checks cannot false-positive
    // on macro-parameterized declarations. Locations map back to original files.
    const fxModule = analyzerProfiler.measure('parse-file-model', () => parseFile(pp, '<unit>'));
    const semanticFindings = analyzerProfiler.measure('analyze-semantics', () => analyzeSemantics({
      modules: new Map([['<unit>', fxModule]]),
      texts: new Map([['<unit>', pp]]),
      textureResolver: (src) => resolveTexture(src, searchPaths.textureSearchPaths),
      imageDims: (f) => {
        try { return probeImageDims(fs.readFileSync(f), f); } catch { return null; }
      },
      rel: (f) => f,
      mapLocation: (l) => mapper.resolve(l),
      lexicalIndex,
    }));
    findings.push(...semanticFindings.map((f) => ({ ...f, file: relativizeSandbox(f.file, sandbox) })));
    // perf model per unit (techniques accumulate across units of the group)
    const unitPerf = analyzerProfiler.measure('analyze-performance-model', () => analyzePerf({
      preprocessed: pp,
      module: fxModule,
      mapperFileFor: (l) => mapper.resolve(l),
      textureFootprintBytes: 0,
      lexicalIndex,
    }));
    if (!perf) perf = unitPerf;
    else {
      perf = {
        techniques: [...perf.techniques, ...unitPerf.techniques],
        totals: {
          techniques: perf.totals.techniques + unitPerf.totals.techniques,
          passes: perf.totals.passes + unitPerf.totals.passes,
          totalPasses: perf.totals.totalPasses + unitPerf.totals.totalPasses,
          totalSamplesPerPixel: perf.totals.totalSamplesPerPixel + unitPerf.totals.totalSamplesPerPixel,
          totalTextureFootprintBytes: perf.totals.totalTextureFootprintBytes,
          estimatedAluWeight: perf.totals.estimatedAluWeight + unitPerf.totals.estimatedAluWeight,
          redundantSampleExpressions: perf.totals.redundantSampleExpressions + unitPerf.totals.redundantSampleExpressions,
          maxTechniqueSamplesPerPixel: Math.max(perf.totals.maxTechniqueSamplesPerPixel, unitPerf.totals.maxTechniqueSamplesPerPixel),
        },
        warnings: [...perf.warnings, ...unitPerf.warnings],
      };
    }
  }
  // Texture footprint from all sandbox modules.
  if (perf) perf.totals.totalTextureFootprintBytes = analyzerProfiler.measure('texture-footprint', () => textureFootprint(cfg, sandbox, sandboxModules));

  // (Raw-module semantics analysis was replaced by preprocessed-unit analysis
  // above; raw modules remain in use for texture footprint and golden snapshots.)
  // Perf-model warning paths are normalized to sandbox-relative form IN PLACE
  // before any consumption (findings list, report JSON, goldens): the mapper
  // emits runId-qualified absolute sandbox paths, which made report JSONs
  // non-deterministic across runs and broke allowlist matching keyed on
  // sandbox-relative paths.
  if (perf) {
    for (const w of perf.warnings) w.file = relativizeSandbox(w.file, sandbox);
    findings.push(...perf.warnings);
  }

  // Deduplicate findings across per-unit analyses (includes shared by several
  // effects produce identical findings per unit).
  analyzerProfiler.measure('finding-deduplication', () => {
    const dedupedFindings: Finding[] = [];
    const seenFindings = new Set<string>();
    for (const f of findings) {
      const key = `${f.rule}|${f.file}|${f.line}|${f.contextHash || f.snippet.slice(0, 60)}`;
      if (seenFindings.has(key)) continue;
      seenFindings.add(key);
      dedupedFindings.push(f);
    }
    findings.length = 0;
    findings.push(...dedupedFindings);
  });

  // allowlist
  const allowlist: AllowlistEntry[] = opts.allowlistPath ? readJson<{ entries: AllowlistEntry[] }>(opts.allowlistPath).entries : cfg.allowlist.entries;
  const { findings: allowlistedFindings, allowlistedCount } = analyzerProfiler.measure('finding-allowlist', () => applyAllowlist(findings, allowlist, group.name));
  // Gate counts must EXCLUDE allowlisted findings: an allowlist entry is the
  // documented, reviewed acceptance of a specific finding, so it must not
  // fail the quality gates (it is still reported, marked as allowlisted).
  const notAllowlisted = (f: Finding) => !f.allowlisted;
  const criticalFindings = allowlistedFindings.filter((f) => notAllowlisted(f) && f.severity === 'error' && f.category === 'numerics').length;
  const semanticCritical = allowlistedFindings.filter((f) => notAllowlisted(f) && f.severity === 'error' && f.category === 'semantics').length;
  const requiredTargetsSet = new Set(targetNames.filter((t) => cfg.targets.targets[t].required));
  const portabilityForRequired = allowlistedFindings.filter(
    (f) => notAllowlisted(f) && f.category === 'portability' && f.severity !== 'info' &&
      (f.target ?? '').split(',').some((t) => requiredTargetsSet.has(t.trim())),
  ).length;
  logger.info(`Static findings: ${allowlistedFindings.length} (${allowlistedCount} allowlisted) — critical numerics: ${criticalFindings}, semantic: ${semanticCritical}, portability(required): ${portabilityForRequired}`);

  // --- 4. goldens ------------------------------------------------------------
  let goldenMatch: 'match' | 'changed' | 'baseline-created' | 'no-baseline' = 'no-baseline';
  if (pipe.goldens) {
    logger.step('Regression goldens');
    const goldenDir = path.join(cfg.root, 'tests', 'regression', 'goldens');
    const goldenFile = path.join(goldenDir, `${group.name}.json`);
    const snapshot = buildGoldenSnapshot(effects, sandbox, sandboxModules, perf);
    if (!isFile(goldenFile)) {
      writeJson(goldenFile, snapshot);
      goldenMatch = 'baseline-created';
      logger.info('No golden existed — baseline recorded.');
    } else {
      const golden = readJson<Record<string, unknown>>(goldenFile);
      const diffs = diffGolden(golden, snapshot);
      if (diffs.length === 0) {
        goldenMatch = 'match';
        logger.info('Golden snapshot matches.');
        // A previous mismatch wrote a debugging snapshot (<group>.last-run.json);
        // the goldens match again, so the stale artifact is removed.
        const staleSnapshot = path.join(goldenDir, `${group.name}.last-run.json`);
        if (isFile(staleSnapshot)) {
          fs.rmSync(staleSnapshot);
          logger.info(`Removed stale golden snapshot: ${group.name}.last-run.json (goldens match again).`);
        }
      } else {
        goldenMatch = 'changed';
        for (const d of diffs.slice(0, 20)) logger.warn(`golden diff: ${d}`);
        writeJson(path.join(goldenDir, `${group.name}.last-run.json`), snapshot);
      }
    }
  }

  // --- 5. stress -------------------------------------------------------------
  const stressResults: ReportRun['stress'] = [];
  if (pipe.stress) {
    logger.step('Stress scenarios');
    // Effects proven to compile cleanly under the default runtime scenario:
    // the reference point for version-guard skip classification.
    const okAtDefault = new Set(compileRuns.filter((r) => r.ok).map((r) => `${r.effect}|${r.target}`));
    const wantedScenarios = opts.scenario && opts.scenario.length > 0
      ? opts.scenario
      : cfg.stress.defaultScenarioSet;
    // Unknown scenario names must be a usage error, not a silent no-op: a
    // typo would otherwise run zero permutations and report a green
    // stress.scenarios gate (mirroring the unknown --target validation).
    const knownScenarios = new Set(scenariosFromStress(cfg, cfg.stress).map((s) => s.name.split('[')[0]));
    const unknownScenarios = wantedScenarios.filter((s) => !knownScenarios.has(s));
    if (unknownScenarios.length > 0) {
      logger.error(`Unknown scenarios: ${unknownScenarios.join(', ')} (known: ${[...knownScenarios].join(', ')})`);
      return { exitCode: EXIT_USAGE, runId, overall: 'fail' };
    }
    const scenarioList = scenariosFromStress(cfg, cfg.stress).filter((s) => {
      const base = s.name.split('[')[0];
      return wantedScenarios.includes(base);
    });
    const stressTargets = targetNames.filter((t) => cfg.targets.targets[t].required);
    // Bound the workload for very large groups, but allow an explicit per-group
    // cap when every production effect needs stress coverage. Production effects
    // keep priority over header-harness fixtures so fixtures cannot displace them.
    const isHarnessEffect = (f: string) => path.relative(sandbox.shadersRoot, f).split(path.sep)[0] === '_harness';
    const productionEffects = effects.filter((f) => !isHarnessEffect(f));
    const orderedEffects = [...productionEffects, ...effects.filter((f) => isHarnessEffect(f))];
    const configuredLimit = cfg.stress.effectLimitByGroup?.[group.name] ?? 8;
    const effectLimit = Number.isInteger(configuredLimit) && configuredLimit > 0 ? configuredLimit : 8;
    const stressEffects = orderedEffects.length <= effectLimit ? orderedEffects : orderedEffects.slice(0, effectLimit);
    logger.info(`Stress: ${scenarioList.length} scenario permutations x ${stressTargets.length} required targets x ${stressEffects.length} effects (limit ${effectLimit})`);
    for (const sc of scenarioList) {
      const reqs = stressEffects.flatMap((effAbs) => {
        const rel = path.relative(sandbox.shadersRoot, effAbs);
        return stressTargets.map((tn) => ({
          sandboxShadersRoot: sandbox!.shadersRoot,
          effectFile: rel,
          includePaths: searchPaths.effectSearchPaths,
          targetName: tn,
          target: cfg.targets.targets[tn],
          scenario: sc.scenario,
          scenarioName: sc.name,
          compilerOutputDir: compilerOutDir,
          timeoutMs: opts.timeoutMs,
        }));
      });
      const runs = await mapLimit(reqs, compileConcurrency, (req) => runCompile(cfg, req));
      const stressSamples = recordCompilerMemorySamples(cfg.reportsDir, runs);
      if (stressSamples > 0) logger.info(`Stress memory profile: sampled peak RSS for ${stressSamples}/${runs.length} compiler processes`);
      // Effects with an intentional minimum-ReShade-version `#error` guard
      // legitimately refuse to compile under older version permutations.
      // Classify those deterministically: all errors must be preprocessor
      // `#error` diagnostics that declare a ReShade version requirement, and
      // the same effect must compile cleanly at the default version. Such
      // runs are recorded as expected skips (visible in the report), never as
      // silent passes or failures.
      const isVersionScenario = sc.name.split('[')[0] === 'reshade-version-range';
      const failedRuns = runs.filter((r) => !r.ok);
      const expectedSkips = isVersionScenario
        ? failedRuns.filter((r) => isExpectedVersionGuardSkip(r, okAtDefault.has(`${r.effect}|${r.target}`), isVersionScenario))
        : [];
      const realFailures = failedRuns.filter((r) => !expectedSkips.includes(r));
      const failures = [...new Set(realFailures.map((r) => `${r.effect} @ ${r.target} (${r.scenario}): ${r.diagnostics.find((d) => d.severity === 'error')?.message ?? 'failed'}`))];
      const skipNote = expectedSkips.length > 0 ? `, ${expectedSkips.length} expected version-guard skip(s) (effect-declared minimum ReShade version)` : '';
      stressResults.push({ scenario: sc.name, detail: `${runs.length} compiles${skipNote}`, ok: failures.length === 0, runs: runs.length, failures });
      logger.info(`  ${sc.name}: ${failures.length === 0 ? (expectedSkips.length > 0 ? `PASS (${expectedSkips.length} version-guard skips)` : 'PASS') : `FAIL (${failures.length})`}`);
    }
  }

  // --- 6. benchmark -----------------------------------------------------------
  let perfVerdict: 'pass' | 'fail' | 'baseline-created' | 'no-baseline' = 'no-baseline';
  let baselineChecks: BaselineCheck[] = [];
  if (pipe.benchmark) {
    logger.step('Benchmark (static cost model + baseline comparison)');
    const baselineDir = path.join(cfg.reportsDir, 'baselines');
    const baselineFile = path.join(baselineDir, `${group.name}.json`);
    const currentMetrics = metricSetOf(perf, compileMs, compileRuns);
    // external frametime ingest
    const frametimeCsv = path.join(cfg.sandboxDir, 'input', group.name, 'frametime.csv');
    if (isFile(frametimeCsv)) {
      const externalTiming = cfg.perfThresholds.externalTiming;
      const ing = ingestFrametimes(readFileText(frametimeCsv), {
        minimumSamples: externalTiming.minSamplesForDecision,
        warmupSamples: externalTiming.warmupSamples,
      });
      if (ing) {
        currentMetrics.externalMeanFrameMs = Number(ing.meanMs.toFixed(3));
        currentMetrics.externalP99FrameMs = Number(ing.p99Ms.toFixed(3));
        currentMetrics.externalFps = Number(ing.fps.toFixed(2));
        currentMetrics.externalTimingPolicyVersion = EXTERNAL_FRAMETIME_POLICY_VERSION;
        currentMetrics.externalTimingMinimumSamples = externalTiming.minSamplesForDecision;
        currentMetrics.externalTimingWarmupSamples = externalTiming.warmupSamples;
        currentMetrics.externalTimingMeasuredSamples = ing.samples;
        currentMetrics.externalTimingWarmupDiscarded = ing.warmupSamplesDiscarded;
        logger.info(
          `Ingested external frametimes: ${ing.samples} measured samples, `
          + `${ing.warmupSamplesDiscarded} warm-up samples discarded, `
          + `mean ${ing.meanMs.toFixed(2)} ms, P99 ${ing.p99Ms.toFixed(2)} ms `
          + `(~${ing.fps.toFixed(1)} FPS)`,
        );
      } else {
        const required = externalTiming.minSamplesForDecision + externalTiming.warmupSamples;
        logger.warn(
          `External frametime input ignored: at least ${required} valid samples are required `
          + `(${externalTiming.warmupSamples} warm-up + ${externalTiming.minSamplesForDecision} measured).`,
        );
      }
    }
    const currentCpu = cpuModel();
    if (!isFile(baselineFile)) {
      writeJson(baselineFile, { createdAt: timestamp(), environment: { cpu: currentCpu ?? 'unknown' }, metrics: currentMetrics });
      perfVerdict = 'baseline-created';
      logger.info('No perf baseline existed — baseline recorded.');
    } else {
      const baselineRaw = readJson<{ metrics: Record<string, number>; environment?: { cpu?: string } }>(baselineFile);
      const baseline = baselineRaw.metrics;
      const baselineCpu = baselineRaw.environment?.cpu;
      const thresholds = {
        ...cfg.perfThresholds.staticMetrics,
        compileTime: cfg.perfThresholds.compileTime,
        ...(cfg.perfThresholds.compileTimeMedian ? { compileTimeMedian: cfg.perfThresholds.compileTimeMedian } : {}),
      };
      // External timing is compared separately from the static cost model.
      // Remove its diagnostic/policy fields from the generic comparison so
      // the mean has exactly one authoritative thresholded result and P99,
      // FPS and sample metadata remain non-gating diagnostics.
      const externalMetricKeys = new Set([
        'externalMeanFrameMs',
        'externalP99FrameMs',
        'externalFps',
        'externalTimingPolicyVersion',
        'externalTimingMinimumSamples',
        'externalTimingWarmupSamples',
        'externalTimingMeasuredSamples',
        'externalTimingWarmupDiscarded',
      ]);
      baselineChecks = compareMetrics(currentMetrics, baseline, thresholds)
        .filter((check) => !externalMetricKeys.has(check.metric));

      // A legacy mean produced without warm-up discard is not comparable to
      // the current configured policy. Report that explicitly and require a
      // new accepted baseline rather than treating policy drift as a shader
      // regression.
      if (Number.isFinite(baseline.externalMeanFrameMs)
        && Number.isFinite(currentMetrics.externalMeanFrameMs)) {
        const baseMs = baseline.externalMeanFrameMs;
        const curMs = currentMetrics.externalMeanFrameMs;
        if (!externalFrametimePolicyMatches(currentMetrics, baseline)) {
          baselineChecks.push({
            metric: 'externalMeanFrameMs',
            baseline: baseMs,
            current: curMs,
            delta: curMs - baseMs,
            deltaPercent: baseMs !== 0 ? ((curMs - baseMs) / Math.abs(baseMs)) * 100 : null,
            verdict: 'info',
            threshold: 'not compared: baseline and candidate use different or legacy frame-time capture policies',
          });
        } else {
          const deltaPct = ((curMs - baseMs) / baseMs) * 100;
          const limit = cfg.perfThresholds.externalTiming.framerateRegressionPercent;
          baselineChecks.push({
            metric: 'externalMeanFrameMs',
            baseline: baseMs,
            current: curMs,
            delta: curMs - baseMs,
            deltaPercent: deltaPct,
            verdict: deltaPct > limit ? 'fail' : deltaPct < 0 ? 'improved' : 'pass',
            threshold: `maxRegressionPercent=${limit}% (matched external frametime policy)`,
          });
        }
      }
      // Compile-time wall-clock metrics are machine- and load-sensitive.
      // When the baseline was recorded on a different CPU, a timing
      // "regression" says nothing about the shaders — downgrade it to info
      // (reported, non-gating). The CPU fingerprint is recorded with every
      // baseline write; same-machine jitter is additionally absorbed by the
      // absolute floors in config/perf-thresholds.json.
      const crossMachineTiming = baselineCpu !== undefined && currentCpu !== undefined && baselineCpu !== currentCpu;
      for (const b of baselineChecks) {
        if (crossMachineTiming && b.verdict === 'fail'
          && (b.metric === 'compileTimeMsTotal' || b.metric === 'compileTimeMsMedian')) {
          b.verdict = 'info';
          b.threshold += ' — downgraded to info: baseline recorded on a different CPU '
            + `${baselineCpu} (current: ${currentCpu}); wall-clock compile times are machine-dependent`;
        }
      }
      const failed = baselineChecks.filter((b) => b.verdict === 'fail');
      perfVerdict = failed.length === 0 ? 'pass' : 'fail';
      for (const b of baselineChecks) {
        const pct = b.deltaPercent === null ? '' : ` (${b.deltaPercent > 0 ? '+' : ''}${b.deltaPercent.toFixed(2)}%)`;
        logger.info(`  ${b.metric}: ${Number.isFinite(b.baseline) ? b.baseline : '—'} -> ${b.current}${pct} [${b.verdict}]`);
      }
      if (shouldPersistPerfBaseline(failed.length)) {
        writeJson(baselineFile, { createdAt: timestamp(), environment: { cpu: currentCpu ?? 'unknown' }, metrics: currentMetrics });
      } else {
        // Preserve the pre-regression baseline: the next run must compare
        // against the same reference so a persistent regression stays visible
        // until it is fixed or the baseline is deliberately re-recorded.
        logger.warn(`Performance baseline NOT updated (${failed.length} regressed metric(s) recorded against it) — fix the regression or delete ${path.relative(cfg.root, baselineFile)} to re-record it.`);
      }
    }
  }

  // --- 7. visual ---------------------------------------------------------------
  let visual: ReportRun['visual'] = null;
  if (pipe.visual) {
    logger.step('Visual regression (external captures)');
    const inputDir = path.join(cfg.sandboxDir, 'input', group.name);
    const pairs = isFile(path.join(inputDir, 'pairs.json'))
      ? readJson<{ base: string; candidate: string; colorSpace?: string }[]>(path.join(inputDir, 'pairs.json'))
      : autoDiscoverPairs(inputDir);
    if (pairs.length === 0) {
      logger.info('No capture pairs supplied — visual validation skipped (documented limitation).');
    } else {
      const space = ((opts.colorSpaces && opts.colorSpaces[0]) ?? cfg.config.visual.defaultColorSpace).toLowerCase();
      const tol = {
        pixelTolerance: cfg.config.visual.pixelTolerance,
        maxDeltaTolerance: cfg.config.visual.maxDeltaTolerance,
        psnrFloor: cfg.config.visual.psnrFloor,
        percentOverToleranceLimit: cfg.config.visual.percentOverToleranceLimit,
        perceptualDerivativeMeanLimit: cfg.config.visual.perceptualDerivativeMeanLimit,
        perceptualDerivativeP99Limit: cfg.config.visual.perceptualDerivativeP99Limit,
        ...(opts.tolerance ? parseToleranceOverride(opts.tolerance) : {}),
      };
      const results = pairs.map((p) => compareImages(
        path.join(inputDir, p.base),
        path.join(inputDir, p.candidate),
        space as 'srgb' | 'scrgb' | 'hlg',
        tol,
        path.join(cfg.artifactsDir, 'diffs', runId, `${path.basename(p.base, path.extname(p.base))}_diff.png`),
      ));
      const allOk = results.every((r) => r.ok);
      const first = results.find((r) => !r.ok);
      visual = {
        scenario: `captures:${pairs.length} space:${space}`,
        ok: allOk,
        detail: allOk
          ? `${pairs.length} capture pair(s) within tolerance in ${space} pipeline.`
          : `visual regression: ${first?.reasons.join('; ')}`,
        metrics: {
          maxDelta: Math.max(...results.map((r) => r.metrics.maxDelta)),
          meanAbsDelta: results.reduce((a, r) => a + r.metrics.meanAbsDelta, 0) / results.length,
          psnr: Math.min(...results.map((r) => r.metrics.psnr)),
          percentOverTolerance: Math.max(...results.map((r) => r.metrics.percentOverTolerance)),
          perceptualDerivativeMean: results.reduce((a, r) => a + r.metrics.perceptualDerivativeMean, 0) / results.length,
          perceptualDerivativeP99: Math.max(...results.map((r) => r.metrics.perceptualDerivativeP99)),
        },
      };
      logger.info(`Visual: ${allOk ? 'PASS' : 'FAIL'} — ${visual.detail}`);
    }
  }

  // --- 8. gates + report --------------------------------------------------------
  const newWarnings = allWarnings.filter((w) => !isCompileWarningAllowlisted(allowlist, group.name, w.code ?? null, normalizeSlashes(w.file))).length;
  // Header coverage: recompute from the sandbox dependency graph so loaded
  // (possibly older) sandboxes are judged on current facts, not stale manifests.
  const coveredRel = new Set(graph.includes.map((f) => normalizeSlashes(path.relative(sandbox.shadersRoot, f))));
  const uncoveredHeaders = computeUncoveredHeaders(cfg, group, coveredRel);
  if (uncoveredHeaders.length > 0) {
    logger.warn(`Header coverage: ${uncoveredHeaders.length} header(s) not reachable from the validated effect set: ${uncoveredHeaders.slice(0, 8).join(', ')}${uncoveredHeaders.length > 8 ? ` (+${uncoveredHeaders.length - 8} more)` : ''}`);
  }

  const gates = evaluateGates({
    requiredTargetsFailed: failedRequired,
    informationalTargetsFailed: opts.strict ? [...failedRequired, ...failedInformational] : failedInformational,
    newWarnings,
    missingIncludes,
    missingTextures,
    criticalFindings,
    portabilityFindingsForRequired: portabilityForRequired,
    semanticCriticalFindings: semanticCritical,
    uncoveredHeaders,
    goldenMatch,
    perfVerdict,
    selectorPermutations,
    stressAttempted: pipe.stress,
    stressFailures: stressResults.filter((s) => !s.ok).map((s) => s.scenario),
    visual: { attempted: visual !== null, ok: visual?.ok === true },
    reportWritten: true,
    strict: opts.strict,
  });

  const inputs = [...effects, ...graph.includes].map((f) => ({
    path: path.relative(sandbox.shadersRoot, f),
    sha256: sha256(readFileText(f)),
  }));

  const report: ReportRun = {
    schemaVersion: 2,
    runId,
    command: pipe.command,
    group: group.name,
    startedAt,
    finishedAt: timestamp(),
    environment: detectEnvironment(cfg.fxcPath),
    configSnapshot: {
      harnessConfig: path.basename(cfg.harnessConfigPath),
      targets: targetNames,
      runtimeDefaults: cfg.config.runtimeDefaults,
      defines: opts.defines,
      strict: opts.strict,
    },
    inputs,
    compile: {
      runs: compileRuns,
      requiredTargetsFailed: failedRequired,
      informationalTargetsFailed: failedInformational,
      warnings: allWarnings,
    },
    dependencies: {
      missingIncludes,
      missingTextures,
      copiedFiles: graph.effects.length + graph.includes.length + graph.textures.filter((t) => t.resolved).length,
    },
    coverage: {
      harnessEffects: sandbox.manifest.harnessEffects ?? [],
      uncoveredHeaders,
    },
    static: { findings: allowlistedFindings, allowlisted: allowlistedCount },
    perf,
    analysisProfile: analyzerProfiler.snapshot(),
    stress: stressResults,
    permutations: selectorPermutations,
    visual,
    gates,
    overall: gates.every((g) => g.status !== 'fail') ? (goldenMatch === 'baseline-created' || perfVerdict === 'baseline-created' ? 'baseline-created' : 'pass') : 'fail',
    limitations: buildLimitations(cfg),
    artifacts: {
      // Harness-root-relative (forward slashes): absolute host paths in the
      // machine-readable report do not reproduce on other machines.
      log: logger.logFile ? harnessRelativePath(cfg, logger.logFile) : '',
      compilerOutput: harnessRelativePath(cfg, compilerOutDir),
      preprocessed: harnessRelativePath(cfg, preprocessedDir),
    },
  };

  logger.step('Report');
  const reportPaths = writeReport(cfg.reportsDir, report, baselineChecks, cfg.config.report.historyKeepRuns);
  logger.info(`Report written: ${reportPaths.latestJson}`);

  const gateSummary = gates.map((g) => `${g.gate}=${g.status}`).join(' ');
  logger.info(`Gates: ${gateSummary}`);
  logger.info(`Overall: ${report.overall.toUpperCase()}`);

  // Sandbox retention: keep the newest run directories (working + output) so
  // repeated pipeline runs reclaim disk without an explicit `clean`.
  pruneSandboxRuns(cfg, logger, runId);

  const exitCode = report.overall === 'fail' ? EXIT_FAILURES : EXIT_OK;
  return { exitCode, runId, overall: report.overall, reportPaths };
}

/**
 * Baseline persistence policy for the performance gate.
 *
 * A passing comparison refreshes the stored baseline (this absorbs benign
 * same-machine wall-clock drift deterministically). A FAILING comparison must
 * NOT update the baseline: overwriting on fail would silently absorb the
 * regression into the new baseline, so the next run passes and the gate can
 * never stay failed — a self-healing, non-deterministic outcome. The policy
 * mirrors the regression-golden flow, which never overwrites a golden on
 * mismatch. To accept an intentional metric change, delete
 * reports/baselines/<group>.json and re-run `harness test`/`benchmark`.
 */
export function shouldPersistPerfBaseline(failedComparisons: number): boolean {
  return failedComparisons === 0;
}

function relativizeSandbox(file: string, sandbox: Sandbox): string {
  const norm = path.normalize(file);
  if (norm.startsWith(sandbox.shadersRoot)) return path.relative(sandbox.shadersRoot, norm);
  if (norm.startsWith(sandbox.root)) return path.relative(sandbox.root, norm);
  return norm;
}

/** Harness-root-relative form of an absolute path, for every artifact/report
 *  location persisted into machine-readable output. Absolute host paths are
 *  non-reproducible across machines (the same reason report inputs are
 *  sandbox-relative); forward slashes keep the JSON stable on Windows. */
export function harnessRelativePath(cfg: ResolvedConfig, p: string): string {
  return normalizeSlashes(path.relative(cfg.root, path.normalize(p)));
}

/** Resolve + validate the compile-matrix target names for a pipeline run.
 *  Exported for the self-test oracle: validation must happen before any
 *  side effect (catalog gates, sandbox preparation), so an invalid --target
 *  is a pure usage error (exit 2) that leaves the tree untouched. */
export function resolvePipelineTargets(cfg: ResolvedConfig, requested: string[] | undefined): { names: string[]; unknown: string[] } {
  const names = requested && requested.length > 0 ? requested : Object.keys(cfg.targets.targets);
  const unknown = names.filter((t) => !cfg.targets.targets[t]);
  return { names, unknown };
}

/** Parse a --tolerance JSON override for the visual comparison thresholds. */
function parseToleranceOverride(json: string): Partial<{ pixelTolerance: number; maxDeltaTolerance: number; psnrFloor: number; percentOverToleranceLimit: number; perceptualDerivativeMeanLimit: number; perceptualDerivativeP99Limit: number }> {
  try {
    const parsed = JSON.parse(json);
    const out: Record<string, number> = {};
    for (const key of ['pixelTolerance', 'maxDeltaTolerance', 'psnrFloor', 'percentOverToleranceLimit', 'perceptualDerivativeMeanLimit', 'perceptualDerivativeP99Limit']) {
      if (parsed[key] !== undefined && Number.isFinite(Number(parsed[key]))) out[key] = Number(parsed[key]);
    }
    return out;
  } catch {
    throw new UsageError(`--tolerance must be a JSON object like '{"pixelTolerance":0.004,"maxDeltaTolerance":0.02,"psnrFloor":42,"percentOverToleranceLimit":0.001,"perceptualDerivativeMeanLimit":0.02,"perceptualDerivativeP99Limit":0.06}'`);
  }
}

function buildLimitations(cfg: ResolvedConfig): string[] {
  const lim: string[] = [];
  lim.push('Compilation-level validation only: no GPU shader execution happens in this harness; ReShade runtimes are Windows-only.');
  if (process.platform !== 'win32') {
    lim.push('DXBC/DXIL backends are shimmed to HLSL codegen on this platform (real D3D bytecode assembly requires Windows with d3dcompiler/DXC).');
  }
  lim.push('Static performance metrics are a heuristic cost model, not measured GPU time; external frametime ingest is supported via sandbox/input/<group>/frametime.csv.');
  lim.push('Numerics analysis proves literal-domain hazards only; symbolic divide-by-zero/NaN risks cannot be proven statically.');
  lim.push('Compute-shader costs are reported per-thread and are not folded into per-pixel metrics.');
  lim.push('Visual regression requires externally captured image pairs in sandbox/input/<group>/; without captures this dimension is skipped, not passed.');
  return lim;
}

function autoDiscoverPairs(inputDir: string): { base: string; candidate: string }[] {
  if (!exists(inputDir)) return [];
  const files = walkFiles(inputDir).map((f) => path.basename(f));
  const pairs: { base: string; candidate: string }[] = [];
  for (const f of files) {
    const m = /^(.+)\.base\.(png|bmp|tga)$/i.exec(f);
    if (!m) continue;
    const cand = files.find((x) => x === `${m[1]}.candidate.${m[2]}`);
    if (cand) pairs.push({ base: f, candidate: cand });
  }
  return pairs;
}

/**
 * Golden snapshots are shared across platforms, so effect paths must use POSIX
 * separators. `path.relative()` emits '\\' on Windows, which made every Windows
 * run report all effect paths as changed and rendered the golden gate unusable.
 * Exported for the selftest that pins this contract.
 */
export function goldenEffectPath(shadersRoot: string, effectPath: string): string {
  // Normalize Windows separators BEFORE the relative walk: on POSIX hosts
  // path.relative() treats '\\' as ordinary filename characters and does not
  // recognize the shared 'C:\...' prefix, so an un-normalized Windows-style
  // pair resolved against the working directory instead of the root (the
  // selftest's explicit Windows-style assertion caught this). Normalizing
  // both inputs to '/' first is a no-op on Windows paths whose separators are
  // already '/' and preserves the exact result everywhere else.
  return path.relative(shadersRoot.replace(/\\/g, '/'), effectPath.replace(/\\/g, '/')).replace(/\\/g, '/');
}

function buildGoldenSnapshot(effects: string[], sandbox: Sandbox, modules: Map<string, ReturnType<typeof parseFile>>, perf: PerfMetrics | null): Record<string, unknown> {
  const techniques: string[] = [];
  const uniforms: string[] = [];
  const textures: string[] = [];
  // Schema-2 detail: per-uniform default value + combo items, so default/label
  // drift is a gate failure for every uniform (schema 1 captured names only).
  // Compact keys keep the golden file size reasonable (~753 uniforms in the
  // EchelonFX group alone).
  const uniformDetails: { n: string; d: string | null | undefined; i?: string[] }[] = [];
  for (const [, mod] of modules) {
    for (const t of mod.techniques) techniques.push(t.name);
    for (const t of mod.textures) textures.push(t.name);
    for (const u of mod.uniforms) {
      uniforms.push(u.name);
      // ui_items uses the documented escaped '\0' terminator (backslash-zero
      // in the source text); split on the escaped form, an actual NUL byte,
      // or the escaped-backslash spelling, whichever the parser preserved.
      const rawItems = typeof u.annotations['ui_items'] === 'string' ? u.annotations['ui_items'] : null;
      const items = rawItems !== null ? rawItems.split(/\\0|\u0000/).filter((s) => s.length > 0) : undefined;
      uniformDetails.push(items !== undefined ? { n: u.name, d: u.defaultValue, i: items } : { n: u.name, d: u.defaultValue });
    }
  }
  uniformDetails.sort((a, b) => (a.n < b.n ? -1 : a.n > b.n ? 1 : 0));
  return {
    schemaVersion: 2,
    // Normalize to POSIX separators: goldens are shared across platforms.
    effects: effects.map((e) => goldenEffectPath(sandbox.shadersRoot, e)),
    techniques: [...new Set(techniques)].sort(),
    uniforms: [...new Set(uniforms)].sort(),
    uniformDetails,
    textures: [...new Set(textures)].sort(),
    metrics: perf ? {
      totalPasses: perf.totals.totalPasses,
      totalSamplesPerPixel: perf.totals.totalSamplesPerPixel,
      estimatedAluWeight: perf.totals.estimatedAluWeight,
      maxTechniqueSamplesPerPixel: perf.totals.maxTechniqueSamplesPerPixel,
    } : null,
  };
}

function diffGolden(golden: Record<string, unknown>, snapshot: Record<string, unknown>): string[] {
  const out: string[] = [];
  for (const key of ['effects', 'techniques', 'uniforms', 'textures']) {
    const a = JSON.stringify(golden[key] ?? []);
    const b = JSON.stringify(snapshot[key] ?? []);
    if (a !== b) out.push(`${key} changed: ${a} -> ${b}`);
  }
  // Schema-2 detail comparison: only when BOTH sides carry the detail list.
  // A schema-1 golden (uniform names only) keeps passing until its group's
  // golden is deliberately re-recorded — the upgrade is per-group, never a
  // silent breaking change for the other groups' stored goldens.
  if (Array.isArray(golden['uniformDetails']) && Array.isArray(snapshot['uniformDetails'])) {
    const a = JSON.stringify(golden['uniformDetails']);
    const b = JSON.stringify(snapshot['uniformDetails']);
    if (a !== b) out.push(`uniformDetails changed (defaults/labels drift): ${a} -> ${b}`);
  }
  const ga = (golden.metrics ?? {}) as Record<string, number>;
  const gb = (snapshot.metrics ?? {}) as Record<string, number>;
  for (const k of Object.keys(gb)) {
    if (ga[k] !== undefined && ga[k] !== gb[k]) out.push(`metric ${k}: ${ga[k]} -> ${gb[k]}`);
  }
  return out;
}

// ---------------------------------------------------------------------------
// commands

/**
 * Codebase-wide cross-effect texture collision check.
 *
 * ReShade merges same-named texture declarations across every loaded effect
 * (source/runtime.cpp); per-effect compilation cannot see those conflicts.
 * This command parses every effect in the shader tree with the vendored
 * compiler (--dump-textures), then simulates the runtime's merge rules over
 * all declarations at once (see analyze/crossEffect.ts for the exact
 * semantics and grounding).
 *
 * Exit codes: 0 clean (or info-only findings), 1 conflicts found,
 * 3 environment (compiler unavailable), 4 internal.
 */
export async function cmdCheckCollisions(cfg: ResolvedConfig, logger: Logger, opts: { runId?: string } = {}): Promise<number> {
  if (!isFile(cfg.fxcPath)) {
    logger.error(`reshade-fxc not available at ${cfg.fxcPath} — run tools/native/reshade-fxc/build.sh first.`);
    return EXIT_ENVIRONMENT;
  }
  const groups = discoverGroups(cfg);
  const scenario = defaultScenario(cfg);
  const outDir = path.join(cfg.artifactsDir, 'texture-dumps', opts.runId ?? `collisions_${timestamp().replace(/[^0-9]/g, '')}`);
  ensureDir(outDir);

  const decls: TextureDecl[] = [];
  const failures: { effect: string; reason: string }[] = [];
  let done = 0;
  const jobs: { effect: string; group: GroupInfo }[] = [];
  for (const g of groups) for (const e of g.effectFiles) jobs.push({ effect: e, group: g });
  // discoverGroups yields absolute effect paths; relativize for the registry.
  for (const j of jobs) {
    if (path.isAbsolute(j.effect)) j.effect = normalizeSlashes(path.relative(cfg.shadersRoot, j.effect));
  }
  const total = jobs.length;
  logger.info(`Cross-effect texture check: parsing ${total} effect(s) across ${groups.length} group(s)...`);

  const { execFile: execFileCb } = await import('node:child_process');
  const runDump = (job: { effect: string }): Promise<void> => new Promise((resolve) => {
    const effectRel = normalizeSlashes(job.effect);
    const effectAbs = path.isAbsolute(job.effect) ? job.effect : path.join(cfg.shadersRoot, job.effect);
    const dumpFile = path.join(outDir, effectRel.replace(/[\\/]/g, '+') + '.dump');
    const args = [
      '--validate', '--hlsl', '--shader-model', '50',
      '--reshade-version', String(scenario.reshadeVersion),
      '--renderer', '0x' + scenario.renderer.toString(16),
      '--color-space', String(scenario.colorSpace),
      '--color-format', String(scenario.colorFormat),
      '--color-bit-depth', String(scenario.colorBitDepth),
      '--width', String(scenario.bufferWidth),
      '--height', String(scenario.bufferHeight),
      '--dump-textures', dumpFile,
    ];
    for (const inc of cfg.effectSearchPaths) args.push('-I', inc);
    args.push(effectAbs);
    // The exit code may be non-zero when the effect records non-fatal
    // diagnostics (e.g. X3020 elsewhere); the dump is still authoritative
    // whenever parsing itself succeeded. Only a missing dump is fatal here.
    execFileCb(cfg.fxcPath, args, { timeout: 60_000, maxBuffer: 16 * 1024 * 1024 }, () => {
      done++;
      if (done % 50 === 0 || done === total) logger.info(`  parsed ${done}/${total}`);
      const readError: { value: string | null } = { value: null };
      const parsed = loadTextureDump(dumpFile, effectRel, effectAbs, (msg) => { readError.value = msg; });
      if (parsed === null) {
        // A missing dump file (ENOENT — the shader did not compile, so the
        // prior compile step never produced a texture dump) is a portability
        // limitation, not a collision-check defect: third-party packages that
        // ship Windows-only include paths (iMMERSE MartysMods `.\MartysMods\`)
        // cannot compile on this Linux sandbox, and the compile failure is
        // already reported by the validate and runtime-warning-audit gates.
        // Skip those here with a warning so the collision check can still
        // verify every shader that DID compile. A readable-but-corrupt dump
        // (any other error) is still a hard failure.
        if (readError.value?.includes('ENOENT')) {
          logger.warn(`skipped ${effectRel}: ${readError.value}`);
        } else {
          failures.push({ effect: effectRel, reason: readError.value ?? 'compiler produced no texture dump (parse failed — see other gates)' });
        }
      } else {
        decls.push(...parsed);
      }
      resolve();
    });
  });

  const CONCURRENCY = 8;
  let cursor = 0;
  async function worker(): Promise<void> {
    while (cursor < jobs.length) {
      const job = jobs[cursor++];
      await runDump(job);
    }
  }
  await Promise.all(Array.from({ length: Math.min(CONCURRENCY, Math.max(1, jobs.length)) }, () => worker()));

  for (const f of failures) {
    logger.error(`FAILED to parse ${f.effect}: ${f.reason}`);
  }
  if (failures.length > 0) {
    return EXIT_FAILURES;
  }

  const result = checkTextureCollisions(decls);
  const errors = result.findings.filter((f) => f.severity === 'error');

  // Informational shared-scratch findings go through the standard allowlist
  // (group + rule [+ file]) so intentional framework sharing is documented
  // in config instead of scrolling past on every run.
  const groupOf = (file: string) => normalizeSlashes(file).split('/')[0] ?? '';
  const infos = result.findings
    .filter((f) => f.severity !== 'error')
    .filter((f) => {
      const g = groupOf(f.file);
      return !cfg.allowlist.entries.some((e) =>
        e.rule === f.rule && (e.group === g || e.group === '*') &&
        (e.file === '*' || e.file === f.file || f.file.endsWith('/' + e.file)));
    });
  const allowlisted = result.findings.length - errors.length - infos.length;

  logger.info(`Scanned ${result.effects} effect(s), ${result.textureNames} distinct texture name(s) (scope-mangled).`);
  if (result.findings.length === 0) {
    logger.info('Cross-effect texture registry: CLEAN — no same-name conflicts across effects.');
    return EXIT_OK;
  }
  for (const f of errors) {
    logger.error(`[${f.rule}] ${f.file} — ${f.message}`);
  }
  for (const f of infos) {
    logger.info(`[${f.rule}] ${f.file} — ${f.message}`);
  }
  logger.info(`Cross-effect texture check: ${errors.length} conflict(s), ${infos.length} informational finding(s)${allowlisted > 0 ? `, ${allowlisted} allowlisted (documented intentional sharing)` : ''}.`);
  return errors.length > 0 ? EXIT_FAILURES : EXIT_OK;
}

export function cmdList(cfg: ResolvedConfig, logger: Logger): number {
  const groups = discoverGroups(cfg);
  logger.info(`Discovered ${groups.length} shader group(s) under ${cfg.shadersRoot}:`);
  for (const g of groups) {
    logger.info(`  ${g.name} — ${g.effectFiles.length} effect file(s)${g.presetFiles.length > 0 ? `, ${g.presetFiles.length} preset(s)` : ''}`);
  }
  return EXIT_OK;
}

export function cmdDoctor(cfg: ResolvedConfig, logger: Logger): number {
  const env = detectEnvironment(cfg.fxcPath, cfg.root);
  logger.info('=== Harness environment report ===');
  logger.info(`OS:            ${env.os} ${env.osVersion} (${env.arch})`);
  logger.info(`Platform:      ${platformId()}`);
  logger.info(`Runtime:       ${env.runtime} ${env.runtimeVersion}`);
  if (env.cpuModel) logger.info(`CPU:           ${env.cpuModel}`);
  if (env.gpu) logger.info(`GPU:           ${env.gpu}`);
  const loader = detectVulkanLoader();
  logger.info(`Vulkan loader: ${loader ?? 'not found (hardware runtime unavailable)'}`);
  // Native tools: report present / executable separately. A present-but-ELF
  // file on Windows is not a capability.
  for (const tool of ['reshade-fxc', 'vkexec', 'efx_catalog', 'efx_texresize']) {
    const bin = resolveTool(cfg.root, tool);
    if (!bin) {
      logger.info(`${tool.padEnd(14)} NOT FOUND (expected under tools/bin/${platformId()}/; run tools/native/build.ps1 or build.sh)`);
      continue;
    }
    const probeArgs = tool === 'vkexec' ? ['self-check'] : tool === 'efx_catalog' ? ['--self-test'] : tool === 'efx_texresize' ? ['--self-test'] : [];
    const probe = probeExecutable(bin, probeArgs, tool === 'vkexec' ? 20000 : 8000);
    const firstProbeLine = probe?.split(/\r?\n/)[0] ?? '';
    const probeStatus = !probe
      ? 'PRESENT BUT NOT EXECUTABLE'
      : /^SKIP\b/i.test(firstProbeLine)
        ? `executable — self-test skipped (${firstProbeLine})`
        : `verified — ${firstProbeLine}`;
    logger.info(`${tool.padEnd(14)} ${probeStatus}`);
  }
  logger.info(`reshade-fxc:   ${env.fxc.available ? `available — ${env.fxc.version}` : `NOT AVAILABLE at ${env.fxc.path ?? cfg.fxcPath} (build it with tools/native/build.ps1 or build.sh)`}`);
  if (env.fxc.backends) {
    for (const [k, v] of Object.entries(env.fxc.backends)) logger.info(`  backend ${k.padEnd(8)} ${v}`);
  }
  const groups = discoverGroups(cfg);
  logger.info(`Shader tree:   ${cfg.shadersRoot} (${groups.length} groups, ${groups.reduce((a, g) => a + g.effectFiles.length, 0)} effects)`);
  logger.info(`Texture tree:  ${cfg.texturesRoot} (${walkFiles(cfg.texturesRoot).length} files)`);
  // Version-marker / backup state (see docs/VERSIONING-AND-BACKUPS.md).
  const backupDir = resolveBackupDir(cfg);
  const marker = getVersionMarkerState(cfg.codebaseRoot);
  const latest = latestBackup(backupDir.dir);
  logger.info(`Codebase root:  ${cfg.codebaseRoot}`);
  logger.info(`Version marker: ${marker.current !== null ? `version-${marker.current}` : 'MISSING (no harness run recorded yet)'}`);
  logger.info(`Backup dir:     ${backupDir.dir} — ${backupDir.reason}`);
  logger.info(`Latest backup:  ${latest ? `${path.basename(latest.file)} (v${latest.version})` : 'none'}`);
  let fresh = true;
  try {
    assertMarkerNotBehind(marker.current, latest);
  } catch (err) {
    if (err instanceof CodebaseBehindError) {
      fresh = false;
      logger.error(`Freshness:      BEHIND — ${err.message}`);
    } else {
      throw err;
    }
  }
  if (fresh) logger.info(`Freshness:      OK${latest && marker.current !== null ? ` (marker ${marker.current} >= backup ${latest.version})` : ''}`);
  // Dependency auto-update state (updatedeps.ts).
  const pin = readUpstreamPin(cfg);
  logger.info(`Compiler pin:   ${pin ? `${pin.repo} ${pin.tag}${pin.commit ? ` @ ${pin.commit.slice(0, 12)}` : ''}` : 'unknown (no upstream.json pin recorded)'}`);
  if (isFile(autoCheckStatePath(cfg))) {
    const st = readJson<{ lastCheckUtc: string | null; lastAppliedTag: string | null; lastError: string | null }>(autoCheckStatePath(cfg));
    logger.info(`Deps autocheck: last ${st.lastCheckUtc ?? 'never'}${st.lastAppliedTag ? `, last applied ${st.lastAppliedTag}` : ''}${st.lastError ? `, last error: ${st.lastError}` : ''} (autoUpdate.enabled=${autoUpdateEnabled(cfg)})`);
  } else {
    logger.info(`Deps autocheck: never run (autoUpdate.enabled=${autoUpdateEnabled(cfg)})`);
  }
  for (const n of env.notes) logger.info(`note: ${n}`);
  if (!fresh) return EXIT_ENVIRONMENT;
  return env.fxc.available ? EXIT_OK : EXIT_ENVIRONMENT;
}

export function cmdClean(cfg: ResolvedConfig, logger: Logger, all: boolean, obsolete = false): number {
  if (obsolete) {
    // Targeted obsolescence sweep: remove only regenerable state that has
    // outlived its configured retention (sandbox runs beyond sandbox.keepRuns,
    // report history beyond report.historyKeepRuns, transient artifacts,
    // bytecode caches and stale golden snapshots). Baselines, goldens,
    // reports/latest and artifacts/captures (user data) are never touched.
    let freed = 0;
    const measureAndRemove = (p: string): number => {
      let bytes = 0;
      try {
        for (const f of walkFiles(p)) bytes += fs.statSync(f).size;
      } catch { /* unreadable: still remove */ }
      fs.rmSync(p, { recursive: true, force: true });
      return bytes;
    };
    const pruneRunDirs = (parent: string, keep: number): { removed: number; bytes: number } => {
      if (!isDir(parent)) return { removed: 0, bytes: 0 };
      const dirs = fs.readdirSync(parent, { withFileTypes: true })
        .filter((e) => e.isDirectory())
        .map((e) => ({ dir: path.join(parent, e.name), mtimeMs: fs.statSync(path.join(parent, e.name)).mtimeMs }))
        .sort((a, b) => b.mtimeMs - a.mtimeMs);
      let removed = 0;
      let bytes = 0;
      for (const { dir } of dirs.slice(keep)) {
        bytes += measureAndRemove(dir);
        removed++;
      }
      return { removed, bytes };
    };

    const keepRuns = cfg.config.sandbox?.keepRuns ?? 10;
    const working = pruneRunDirs(path.join(cfg.sandboxDir, 'working'), keepRuns);
    const output = pruneRunDirs(path.join(cfg.sandboxDir, 'output'), keepRuns);
    freed += working.bytes + output.bytes;
    if (working.removed + output.removed > 0) {
      logger.info(`Pruned ${working.removed + output.removed} sandbox run(s) beyond the newest ${keepRuns} (working ${working.removed}, output ${output.removed}).`);
    }

    const keepHistory = cfg.config.report?.historyKeepRuns ?? 30;
    const history = pruneRunDirs(path.join(cfg.reportsDir, 'history'), keepHistory);
    freed += history.bytes;
    if (history.removed > 0) {
      logger.info(`Pruned ${history.removed} report-history run(s) beyond the newest ${keepHistory}.`);
    }

    let artifactsBytes = 0;
    for (const sub of ['logs', 'compiler-output', 'metrics', 'diffs', 'ci', 'preprocessed', 'texture-dumps', 'deps-update', 'runtime-warning-audit']) {
      artifactsBytes += measureAndRemove(path.join(cfg.artifactsDir, sub));
      ensureDir(path.join(cfg.artifactsDir, sub));
    }
    freed += artifactsBytes;

    let pycacheBytes = 0;
    const pycache = path.join(cfg.root, 'scripts', '__pycache__');
    if (isDir(pycache)) {
      pycacheBytes = measureAndRemove(pycache);
      freed += pycacheBytes;
    }

    let staleSnapshots = 0;
    const staleGoldenDir = path.join(cfg.root, 'tests', 'regression', 'goldens');
    if (isDir(staleGoldenDir)) {
      for (const entry of fs.readdirSync(staleGoldenDir)) {
        if (entry.endsWith('.last-run.json')) {
          freed += fs.statSync(path.join(staleGoldenDir, entry)).size;
          fs.rmSync(path.join(staleGoldenDir, entry));
          staleSnapshots++;
        }
      }
    }

    const parts = [`${humanBytes(freed)} freed`];
    if (working.removed + output.removed > 0) parts.push('sandbox runs pruned');
    if (history.removed > 0) parts.push('report history pruned');
    if (artifactsBytes > 0) parts.push('transient artifacts cleared');
    if (pycacheBytes > 0) parts.push('bytecode caches cleared');
    if (staleSnapshots > 0) parts.push(`${staleSnapshots} stale golden snapshot(s) removed`);
    logger.info(`Obsolete harness files removed: ${parts.join(', ') || 'nothing to remove'}.`);
    return EXIT_OK;
  }
  const workingDir = path.join(cfg.sandboxDir, 'working');
  fs.rmSync(workingDir, { recursive: true, force: true });
  ensureDir(workingDir);
  const outDir = path.join(cfg.sandboxDir, 'output');
  fs.rmSync(outDir, { recursive: true, force: true });
  ensureDir(outDir);
  if (all) {
    fs.rmSync(path.join(cfg.reportsDir, 'history'), { recursive: true, force: true });
    ensureDir(path.join(cfg.reportsDir, 'history'));
    // Every regenerable artifacts/ transient (the backup-excluded set) is
    // cleared; artifacts/captures holds externally supplied visual-comparison
    // inputs (user data, not harness output) and is deliberately kept.
    for (const sub of ['logs', 'compiler-output', 'metrics', 'diffs', 'ci', 'preprocessed', 'texture-dumps', 'deps-update', 'runtime-warning-audit']) {
      fs.rmSync(path.join(cfg.artifactsDir, sub), { recursive: true, force: true });
      ensureDir(path.join(cfg.artifactsDir, sub));
    }
    // Stale golden debugging snapshots are not goldens; clear them too.
    const staleGoldenDir = path.join(cfg.root, 'tests', 'regression', 'goldens');
    if (isDir(staleGoldenDir)) {
      let staleSnapshots = 0;
      for (const entry of fs.readdirSync(staleGoldenDir)) {
        if (entry.endsWith('.last-run.json')) {
          fs.rmSync(path.join(staleGoldenDir, entry));
          staleSnapshots++;
        }
      }
      if (staleSnapshots > 0) logger.info(`Removed ${staleSnapshots} stale golden snapshot(s) (*.last-run.json).`);
    }
    logger.info('Cleaned sandbox, reports/history and artifacts (baselines and goldens kept).');
  } else {
    logger.info('Cleaned sandbox working and output directories.');
  }
  return EXIT_OK;
}

export async function cmdPromote(cfg: ResolvedConfig, logger: Logger, group: GroupInfo, opts: GlobalOptions): Promise<number> {
  // Freshness guard: promotion writes to the production tree, so it must be
  // refused when the working codebase is behind the most recent backup (it
  // was reverted to an earlier state and must be restored first — see
  // docs/VERSIONING-AND-BACKUPS.md).
  try {
    assertCodebaseFresh(cfg);
  } catch (err) {
    if (err instanceof CodebaseBehindError) {
      logger.error(err.message);
      return EXIT_ENVIRONMENT;
    }
    throw err;
  }
  // Load the latest report for gates.
  const latestJson = path.join(cfg.reportsDir, 'latest', `${group.name}.json`);
  if (!isFile(latestJson)) {
    logger.error(`No report found for group '${group.name}'. Run validate/test first.`);
    return EXIT_FAILURES;
  }
  const report = readJson<ReportRun>(latestJson);
  const sandbox = loadSandbox(cfg, opts.runId ?? report.runId);
  if (!sandbox) {
    logger.error(`Sandbox run '${opts.runId ?? report.runId}' not found (sandbox may have been cleaned). Re-run prepare with --run-id to keep it.`);
    return EXIT_FAILURES;
  }
  // Bind --apply to the most recent reviewed package for this group+runId (if
  // one exists): the applied change set must be the reviewed one. See
  // buildPromotionPackage and docs/PROMOTION.md.
  let priorChangedFiles: { file: string; status: string }[] | undefined;
  if (opts.apply) {
    const promoDir = path.join(cfg.reportsDir, 'history', report.runId, 'promotion');
    const candidates = (isDir(promoDir) ? fs.readdirSync(promoDir) : [])
      .filter((d) => d.startsWith(`${group.name}_`) && d.endsWith(`_${sandbox.runId}`))
      .sort();
    const latestPkg = candidates.at(-1);
    const manifestFile = latestPkg ? path.join(promoDir, latestPkg, 'manifest.json') : null;
    if (manifestFile && isFile(manifestFile)) {
      try {
        const m = readJson<{ changedFiles?: { file: string; status: string }[] }>(manifestFile);
        if (Array.isArray(m.changedFiles)) priorChangedFiles = m.changedFiles;
      } catch { /* unreadable prior manifest: skip binding, apply proceeds as before */ }
    }
  }
  const result = buildPromotionPackage({
    prodShadersRoot: cfg.shadersRoot,
    prodTexturesRoot: cfg.texturesRoot,
    sandboxShadersRoot: sandbox.shadersRoot,
    sandboxTexturesRoot: sandbox.texturesRoot,
    runId: sandbox.runId,
    group: group.name,
    gates: report.gates,
    force: opts.force,
    outRoot: path.join(cfg.reportsDir, 'history', report.runId),
    apply: opts.apply,
    prodRepoRoot: path.dirname(cfg.shadersRoot),
    priorChangedFiles,
  });
  if (!result.ok) {
    logger.error(result.reason ?? 'promotion failed');
    return EXIT_FAILURES;
  }
  if (result.applied) {
    logger.info(`Patch APPLIED to production tree (backup branch created when in git): ${result.patchFile}`);
    // Policy (docs/VERSIONING-AND-BACKUPS.md): every completed promotion that
    // patched the production tree is immediately snapshotted into a versioned
    // backup archive (Shaders/ + Textures/ + qa/integrations/reshade/ + the marker) so the
    // patched state can be restored if the environment reverts the filesystem.
    const backup = await createBackup(cfg);
    logger.info(`Backup created: ${backup.fileName} (v${backup.version}, ${backup.entries} ZIP entries — Shaders ${backup.counts.shaders}, Textures ${backup.counts.textures}, Harness ${backup.counts.harness}, repository metadata ${backup.counts.repository}, marker ${backup.counts.markers}; ${humanBytes(backup.bytes)}) -> ${path.dirname(backup.zipPath)}`);
    if (backup.removedOldest.length > 0) {
      logger.info(`  retention cap: removed ${backup.removedOldest.length} oldest backup(s): ${backup.removedOldest.map((f) => path.basename(f)).join(', ')}`);
    }
  } else if (result.changedFiles.length === 0) {
    logger.info(result.reason ?? 'nothing to promote');
  } else {
    logger.info(`Promotion package built for review: ${result.packageDir}`);
    logger.info(`  ${result.changedFiles.length} changed file(s); review REVIEW.md and changes.patch, then run with --apply to integrate.`);
  }
  return EXIT_OK;
}

export function cmdReport(cfg: ResolvedConfig, logger: Logger, group: GroupInfo): number {
  const latestJson = path.join(cfg.reportsDir, 'latest', `${group.name}.json`);
  if (!isFile(latestJson)) {
    logger.error(`No report found for group '${group.name}'.`);
    return EXIT_FAILURES;
  }
  const run = readJson<ReportRun>(latestJson);
  const baselineChecks = isFile(path.join(cfg.reportsDir, 'history', run.runId, 'baseline-checks.json'))
    ? readJson<BaselineCheck[]>(path.join(cfg.reportsDir, 'history', run.runId, 'baseline-checks.json'))
    : [];
  const md = renderMarkdownReport(run, baselineChecks);
  const outMd = path.join(cfg.reportsDir, 'latest', `${group.name}.md`);
  writeText(outMd, md);
  logger.info(`Report regenerated: ${outMd}`);
  logger.info(`Overall: ${run.overall.toUpperCase()}; gates: ${run.gates.map((g) => `${g.gate}=${g.status}`).join(', ')}`);
  return run.overall === 'fail' ? EXIT_FAILURES : EXIT_OK;
}

/** `harness version [sync]` — version-marker status, freshness check, and
 *  post-restore marker re-alignment (see docs/VERSIONING-AND-BACKUPS.md). */
export function cmdVersion(cfg: ResolvedConfig, logger: Logger, sync: boolean): number {
  const backupDir = resolveBackupDir(cfg);
  if (sync) {
    const latest = latestBackup(backupDir.dir);
    const r = latest !== null
      ? syncVersionMarker(cfg.codebaseRoot, latest.version)
      : { version: getVersionMarkerState(cfg.codebaseRoot).current ?? 0, changed: false };
    logger.info(
      latest === null
        ? 'sync: no backups exist; marker left unchanged'
        : `Version marker synced: version-${r.version}${r.changed ? ' (raised to the latest backup version)' : ' (already at or above the latest backup version)'}`,
    );
  }
  const marker = getVersionMarkerState(cfg.codebaseRoot);
  const latest = latestBackup(backupDir.dir);
  logger.info('=== Version marker status ===');
  logger.info(`Codebase root:  ${cfg.codebaseRoot}`);
  logger.info(
    `Marker:         ${marker.current !== null ? `version-${marker.current} (${marker.files.map((f) => path.basename(f)).join(', ')})` : 'MISSING (no harness run recorded yet)'}`,
  );
  logger.info(`Backup dir:     ${backupDir.dir}`);
  logger.info(`  detection:    ${backupDir.reason}`);
  logger.info(`Latest backup:  ${latest ? `${path.basename(latest.file)} (v${latest.version})` : 'none'}`);
  const backups = listBackups(backupDir.dir);
  const groupBackups = listGroupBackups(backupDir.dir);
  const keptTotal = backups.length + groupBackups.length;
  const keepMax = cfg.config.backup?.keepMax ?? DEFAULT_KEEP_MAX;
  logger.info(`Backups kept:   ${backups.length} full + ${groupBackups.length} group = ${keptTotal} (folder-wide cap ${keepMax})`);
  // Retention is enforced inside createBackup/createGroupBackup (one
  // folder-wide pool spanning both archive kinds); a cap exceeded by other
  // means (restored archives, hand copies) would otherwise drift indefinitely.
  // Reconcile on read so the reported state and the cap agree.
  if (keptTotal > keepMax) {
    const removed = enforceRetention(backupDir.dir, keepMax);
    for (const f of removed) logger.warn(`retention: removed oldest backup ${path.basename(f)} (cap ${keepMax})`);
  }
  let code = EXIT_OK;
  try {
    assertMarkerNotBehind(marker.current, latest);
    logger.info(
      `Freshness:      OK${latest && marker.current !== null ? ` (marker ${marker.current} >= backup ${latest.version})` : ''}`,
    );
  } catch (err) {
    if (err instanceof CodebaseBehindError) {
      logger.error(`Freshness:      BEHIND — ${err.message}`);
      code = EXIT_ENVIRONMENT;
    } else {
      throw err;
    }
  }
  return code;
}

/** `harness backup [restore|<group>]` — create a full or group-scoped backup
 *  archive, restore the latest full archive, or restore one group's
 *  Shaders/Textures from its newest group archive. */
export async function cmdBackup(
  cfg: ResolvedConfig,
  logger: Logger,
  opts: { restore?: boolean; group?: GroupInfo; includeGpuRuntime?: boolean } = {},
): Promise<number> {
  const { restore = false, group, includeGpuRuntime = false } = opts;
  if (restore && group) {
    // Group-scoped restore: writes back only Shaders/ + Textures/ entries of
    // the newest archive for that group; qa/integrations/reshade/ and the version marker are
    // deliberately untouched (never regresses harness source, never moves
    // the marker).
    const r = await restoreLatestGroupBackup(cfg, group.name);
    logger.info(`Restored group '${r.group}': ${r.filesRestored} file(s) from ${r.fileName} (v${r.version})`);
    logger.info(`  only Shaders/ + Textures/ entries were restored (${r.harnessAndMarkerSkipped} qa/integrations/reshade/marker entries skipped; version marker unchanged)`);
    return EXIT_OK;
  }
  if (restore) {
    const r = await restoreLatestBackup(cfg);
    logger.info(`Restored ${r.filesRestored} file(s) from ${path.basename(r.zipPath)} (v${r.version}) over the codebase root`);
    logger.info(`Version marker synced to version-${r.markerVersion}`);
    return EXIT_OK;
  }
  // Freshness guard (automated): before creating a new archive, verify the
  // working codebase is at least as new as the most recent backup. A marker
  // behind the newest backup means the environment reverted the filesystem —
  // archiving that state would silently replace the newest good snapshot
  // with an outdated one, so the command refuses and points at the restore.
  try {
    const fresh = assertCodebaseFresh(cfg);
    logger.info(`Freshness check: version marker ${fresh.markerVersion} >= latest backup ${fresh.latestBackup ? `v${fresh.latestBackup.version}` : '(none yet)'} — codebase is current`);
  } catch (err) {
    if (err instanceof CodebaseBehindError) {
      logger.error(err.message);
      logger.error(`Automated repair: run 'harness backup restore' (restores the newest archive over the codebase root and re-syncs the version marker), then re-run this command.`);
      return EXIT_ENVIRONMENT;
    }
    throw err;
  }
  if (group) {
    const r = await createGroupBackup(cfg, group, { includeGpuRuntime });
    logger.info(`Group backup created: ${r.fileName} (v${r.version}, group '${group.name}'; optional GPU runtime ${includeGpuRuntime ? 'included' : 'omitted'})`);
    logger.info(
      `  ${r.entries} ZIP entries — Shaders/${group.name} ${r.counts.shaders}, Textures ${r.counts.textures}, Harness ${r.counts.harness}, repository metadata ${r.counts.repository}, marker ${r.counts.markers}; ${humanBytes(r.bytes)} -> ${path.dirname(r.zipPath)}`,
    );
    if (r.removedOldest.length > 0) {
      logger.info(
        `  retention cap: removed ${r.removedOldest.length} oldest backup(s): ${r.removedOldest.map((f) => path.basename(f)).join(', ')}`,
      );
    }
    return EXIT_OK;
  }
  const r = await createBackup(cfg, { includeGpuRuntime });
  logger.info(`Backup created: ${r.fileName} (v${r.version}; optional GPU runtime ${includeGpuRuntime ? 'included' : 'omitted'})`);
  logger.info(
    `  ${r.entries} ZIP entries — Shaders ${r.counts.shaders}, Textures ${r.counts.textures}, Harness ${r.counts.harness}, repository metadata ${r.counts.repository}, marker ${r.counts.markers}; ${humanBytes(r.bytes)} -> ${path.dirname(r.zipPath)}`,
  );
  if (r.removedOldest.length > 0) {
    logger.info(
      `  retention cap: removed ${r.removedOldest.length} oldest backup(s): ${r.removedOldest.map((f) => path.basename(f)).join(', ')}`,
    );
  }
  return EXIT_OK;
}

/** Record a completed harness execution in the version marker. Called by the
 *  CLI after every command that finished its work (success or test failure);
 *  pre-work aborts (usage errors, freshness-guard refusals) do not count.
 *
 *  Freshness is re-checked here on purpose: without it, repeatedly running a
 *  command that does not itself touch the sandbox (list, doctor, selftest, …)
 *  could advance a reverted codebase's marker up to the latest backup version
 *  and thereby launder a stale tree past the prepare/promote freshness guard.
 *  A marker on a reverted codebase must never move forward. */
export function recordCompletedRun(cfg: ResolvedConfig, logger: Logger): void {
  try {
    assertCodebaseFresh(cfg);
  } catch (err) {
    if (err instanceof CodebaseBehindError) {
      logger.error(`version marker NOT advanced — ${err.message}`);
      return;
    }
    throw err;
  }
  const r = bumpVersionMarker(cfg.codebaseRoot);
  logger.info(`version marker: ${path.basename(r.file)} (harness run recorded)`);
}
