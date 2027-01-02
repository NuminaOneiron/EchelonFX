/**
 * Harness self-tests: validate the harness itself. Run via `harness selftest`
 * (wired into CI). Current suite coverage is maintained in docs/SELF-TESTS.md;
 * keep this header stable rather than duplicating a brittle suite count.
 */
import * as fs from 'node:fs';
import { createHash } from 'node:crypto';
import * as os from 'node:os';
import * as path from 'node:path';
import { spawnSync } from 'node:child_process';
import type { ResolvedConfig } from './config.ts';
import { Logger } from './log.ts';
import { EXIT_FAILURES, EXIT_OK, type CompileRun, type Diagnostic, type GroupInfo } from './types.ts';
import { decodeBmp, decodeImage, decodePng, decodeTga, encodeBmp, encodePng, encodeTga, probeImageDims } from './image.ts';
import { compareImages } from './diff.ts';
import { hlgToLinear, linearToHlg, linearToSrgb, srgbToLinear } from './color.ts';
import { collectDefines, parseFile, parseModule, resolveAnnotationString, stripComments, LineMapper } from './fxlang.ts';
import { buildDependencyGraph, resolveTexture } from './deps.ts';
import { buildArgs, parseRendererHex } from './compile.ts';
import { analyzeUnit, applyAllowlist } from './analyze/index.ts';
import { analyzeSemantics } from './analyze/semantics.ts';
import { analyzePerf } from './analyze/perf.ts';
import { checkTextureCollisions, loadTextureDump, parseTextureDump, type TextureDecl } from './analyze/crossEffect.ts';
import { compareMetrics, compileTimeStats, externalFrametimePolicyMatches, ingestFrametimes, mad, median, metricSetOf } from './metrics.ts';
import { isCompileWarningAllowlisted } from './analyze/index.ts';
import { isExpectedVersionGuardSkip, isVersionGuardDiagnostic, parseDiagnostics } from './compile.ts';
import { buildPromotionPackage, unifiedDiff, parseUnifiedPatch, applyUnifiedPatch } from './promote.ts';
import { loadConfigs } from './config.ts';
import { generateFixtures } from './genfixtures.ts';
import { computeUncoveredHeaders, discoverGroups, prepareSandbox, pruneSandboxRuns, sandboxSearchPaths } from './sandbox.ts';
import { runPipeline, resolveTextureDimensionExpression, isRuntimeProvidedTexture, textureAllocationBytes, shouldPersistPerfBaseline, harnessRelativePath, resolvePipelineTargets, goldenEffectPath, type GlobalOptions } from './commands.ts';
import { isFile, readJson, walkFiles } from './util.ts';
import { crc32, dosDateTime, zipCreate, zipRead, zipWriteFd, type ZipEntryInput } from './zip.ts';
import { zipWriteFileStreaming, zipIterFileEntries, zipExtractFile } from './zip-stream.ts';
import {
  assertMarkerNotBehind, bumpVersionMarker, getVersionMarkerState, setVersionMarker,
  syncVersionMarker, CodebaseBehindError,
} from './version.ts';
import {
  assertCodebaseFresh, BACKUP_NAME_RE, createBackup, createGroupBackup, HARNESS_BACKUP_EXCLUDES, latestBackup,
  listBackups, listGroupBackups, parseGroupBackupName, resolveBackupDir, restoreLatestBackup,
  restoreLatestGroupBackup, isExcludedHarnessPath, isOptionalGpuRuntimePath, isTransientEchelonFxPath, filterEchelonFxFiles, harnessBackupEntries,
} from './backup.ts';
import { cmdBackup, cmdVersion } from './commands.ts';
import { evaluateGates } from './gates.ts';
import { aggregateSelectorPermutationResults, buildQualityImplementationPlan } from './permutations.ts';
import { planCompileConcurrency, recordCompilerMemorySamples, readWindowsPeakRss, readWindowsPeakCommit } from './resources.ts';
import { toolCandidates } from './platform.ts';
import { LexicalIndex, scanCode, MATH_INTRINSICS, SAMPLE_INTRINSICS } from './analyze/shared.ts';
import { extractPngColorMetadata, optimizePngLosslessly, restorePngColorMetadata } from './png-optimizer.ts';
import { PhaseProfiler } from './profiling.ts';

let passed = 0;
let failed = 0;
const failures: string[] = [];

function assert(cond: boolean, label: string, detail?: string): asserts cond {
  if (cond) {
    passed++;
  } else {
    failed++;
    failures.push(`${label}${detail ? `: ${detail}` : ''}`);
  }
}

function approx(a: number, b: number, eps: number): boolean {
  return Math.abs(a - b) <= eps;
}

function defaultOpts(): GlobalOptions {
  return {
    json: false, strict: false, verbose: false, quiet: true, noColor: true,
    defines: {}, force: false, apply: false, timeoutMs: 120_000, concurrency: 8,
  };
}

/** Build a config view rooted at the fixtures (for integration tests). */
function fixtureConfig(cfg: ResolvedConfig): ResolvedConfig {
  const fx = structuredClone(cfg) as ResolvedConfig;
  fx.shadersRoot = path.join(cfg.fixturesDir, 'shader-groups');
  fx.texturesRoot = path.join(cfg.fixturesDir, 'textures');
  fx.sandboxDir = path.join(cfg.fixturesDir, '..', 'sandbox');
  fx.reportsDir = path.join(cfg.fixturesDir, '..', 'reports');
  fx.artifactsDir = path.join(cfg.fixturesDir, '..', 'artifacts');
  const collect = (base: string): string[] => {
    const dirs: string[] = [];
    if (!fs.existsSync(base)) return dirs;
    const visit = (dir: string) => {
      dirs.push(dir);
      for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
        if (e.isDirectory()) visit(path.join(dir, e.name));
      }
    };
    visit(base);
    return dirs.sort((a, b) => a.toLowerCase().localeCompare(b.toLowerCase()));
  };
  fx.effectSearchPaths = collect(fx.shadersRoot);
  fx.textureSearchPaths = collect(fx.texturesRoot);
  // Hermetic: the fixtures tree acts as its own codebase root, so freshness
  // checks inside prepareSandbox never depend on (or touch) the production
  // marker/backup state of the real repository. An ambient explicit
  // backup.dir would route the freshness guard at the real archive store
  // (first match wins) and break that hermeticity, so neutralize it here.
  fx.config = { ...fx.config, backup: {} };
  fx.codebaseRoot = path.dirname(fx.shadersRoot);
  return fx;
}

export async function runSelfTests(cfg: ResolvedConfig, logger: Logger, filter?: string): Promise<number> {
  passed = 0;
  failed = 0;
  failures.length = 0;
  const run = async (name: string, fn: () => void | Promise<void>): Promise<void> => {
    if (filter && !name.includes(filter)) return;
    logger.step(`selftest: ${name}`);
    try {
      await fn();
    } catch (err) {
      failed++;
      failures.push(`${name} threw: ${(err as Error).message}`);
    }
  };

  // ---------------------------------------------------------------- 1. color
  await run('color', () => {
    // sRGB anchors (published values).
    assert(approx(srgbToLinear(0.5), 0.21404114, 1e-7), 'srgbToLinear(0.5) anchor', String(srgbToLinear(0.5)));
    assert(approx(srgbToLinear(0.04045), 0.04045 / 12.92, 1e-12), 'srgbToLinear knee anchor');
    assert(approx(linearToSrgb(0.21404114), 0.5, 1e-7), 'linearToSrgb anchor');
    // Round trips across the range.
    for (let v = 0; v <= 1.0001; v += 0.05) {
      assert(approx(linearToSrgb(srgbToLinear(v)), v, 1e-9), `srgb round trip @${v.toFixed(2)}`);
    }
    // HLG round trips.
    for (let v = 0; v <= 1.0001; v += 0.05) {
      assert(approx(hlgToLinear(linearToHlg(v)), v, 1e-9), `hlg round trip @${v.toFixed(2)}`);
    }
    // HLG knee anchors.
    assert(approx(linearToHlg(1 / 12), 0.5, 1e-9), 'hlg knee at E=1/12');
    assert(approx(hlgToLinear(0.5), 1 / 12, 1e-9), 'hlg inverse knee at 0.5');
    // BT.2100 published table anchor: OETF(0.5) ~ 0.8717.
    assert(approx(linearToHlg(0.5), 0.87163027, 1e-4), 'hlg OETF(0.5) BT.2100 table anchor', String(linearToHlg(0.5)));
    // scRGB is identity-linear (no transfer) — enforced by decodeToLinear in diff path.
    // Negative-input mirroring.
    assert(approx(hlgToLinear(-0.25), -hlgToLinear(0.25), 1e-12), 'hlg negative mirror');
  });

  // ---------------------------------------------------------------- 2. image
  await run('image', () => {
    // PNG round trip
    const w = 13, h = 7;
    const src = new Uint8Array(w * h * 4);
    for (let i = 0; i < src.length; i++) src[i] = (i * 17 + 3) & 0xff;
    const png = encodePng(w, h, src, 4);
    const dec = decodePng(png);
    assert(dec.width === w && dec.height === h, 'png dims');
    let ok = true;
    for (let i = 0; i < src.length; i++) if (Math.abs(dec.data[i] - src[i] / 255) > 1e-6) { ok = false; break; }
    assert(ok, 'png round trip pixel-exact');
    // Lossless optimization must preserve every decoded RGBA byte while
    // allowing a different but standards-compliant PNG row-filter stream.
    const patterned = Buffer.alloc(64 * 64 * 4);
    for (let y = 0; y < 64; y++) for (let x = 0; x < 64; x++) {
      const o = (y * 64 + x) * 4;
      patterned[o] = (x * 3) & 0xff;
      patterned[o + 1] = (y * 5) & 0xff;
      patterned[o + 2] = ((x + y) * 2) & 0xff;
      patterned[o + 3] = (x ^ y) & 0xff;
    }
    const originalPng = encodePng(64, 64, patterned, 4);
    const optimizedPng = optimizePngLosslessly(originalPng);
    const originalPixels = decodePng(originalPng).data;
    const optimizedPixels = decodePng(optimizedPng.data).data;
    assert(optimizedPng.changed && optimizedPng.optimizedBytes < optimizedPng.originalBytes, 'PNG optimizer reduces a correlated RGBA fixture');
    assert(Buffer.from(originalPixels.buffer).equals(Buffer.from(optimizedPixels.buffer)), 'PNG optimizer preserves exact decoded RGBA values and alpha');
    assert(Boolean(optimizedPng.pixelSha256) && Boolean(optimizedPng.metadataSha256), 'PNG optimizer returns pixel and metadata integrity hashes');
    // The native C resizer reconstructs PNGs and intentionally emits only
    // IHDR/IDAT/IEND. The Harness wrapper must restore source color-space
    // chunks exactly, then recompress IDAT without changing any samples.
    const makePngChunk = (type: string, payload: Buffer): Buffer => {
      const chunk = Buffer.alloc(12 + payload.length);
      chunk.writeUInt32BE(payload.length, 0);
      chunk.write(type, 4, 4, 'ascii');
      payload.copy(chunk, 8);
      chunk.writeUInt32BE(crc32(chunk.subarray(4, 8 + payload.length)), 8 + payload.length);
      return chunk;
    };
    const gammaChunk = makePngChunk('gAMA', Buffer.from([0, 0, 0xb1, 0x8f])); // 0.45455
    const srgbChunk = makePngChunk('sRGB', Buffer.from([0])); // perceptual intent
    const ihdrEnd = 33;
    const profiledPng = Buffer.concat([originalPng.subarray(0, ihdrEnd), gammaChunk, srgbChunk, originalPng.subarray(ihdrEnd)]);
    const sourceColorChunks = extractPngColorMetadata(profiledPng);
    const restoredPng = restorePngColorMetadata(originalPng, sourceColorChunks);
    assert(restoredPng.changed && restoredPng.restoredTypes.join(',') === 'gAMA,sRGB', 'PNG resize wrapper restores source gamma and sRGB chunks');
    const roundTripMetadata = extractPngColorMetadata(restoredPng.data);
    assert(Buffer.concat(roundTripMetadata).equals(Buffer.concat(sourceColorChunks)), 'PNG color metadata chunk bytes and order remain exact');
    const optimizedProfiled = optimizePngLosslessly(restoredPng.data);
    assert(Buffer.from(decodePng(optimizedProfiled.data).data.buffer).equals(Buffer.from(decodePng(profiledPng).data.buffer)), 'profiled PNG optimization preserves exact RGBA sample bytes');
    assert(Buffer.concat(extractPngColorMetadata(optimizedProfiled.data)).equals(Buffer.concat(sourceColorChunks)), 'PNG optimizer retains restored color metadata exactly');
    // BMP round trip
    const bmp = encodeBmp(w, h, src, 4);
    const decB = decodeBmp(bmp);
    assert(decB.width === w && decB.height === h, 'bmp dims');
    ok = true;
    for (let i = 0; i < src.length; i++) if (Math.abs(decB.data[i] - src[i] / 255) > 1e-6) { ok = false; break; }
    assert(ok, 'bmp round trip pixel-exact');
    // TGA round trip
    const tga = encodeTga(w, h, src, 4);
    const decT = decodeTga(tga);
    assert(decT.width === w && decT.height === h, 'tga dims');
    ok = true;
    for (let i = 0; i < src.length; i++) if (Math.abs(decT.data[i] - src[i] / 255) > 1e-6) { ok = false; break; }
    assert(ok, 'tga round trip pixel-exact');
    // RLE TGA decode: craft a tiny RLE TGA manually (type 10, 2x1, 32bpp)
    const rleHeader = Buffer.alloc(18);
    rleHeader[2] = 10; rleHeader.writeUInt16LE(2, 12); rleHeader.writeUInt16LE(1, 14); rleHeader[16] = 32; rleHeader[17] = 8;
    const rleBody = Buffer.from([0x81, 10, 20, 30, 255]); // one RLE packet: repeat pixel 2x
    const decR = decodeTga(Buffer.concat([rleHeader, rleBody]));
    assert(decR.width === 2 && decR.height === 1, 'tga rle dims');
    assert(approx(decR.data[0], 30 / 255, 1e-6) && approx(decR.data[4], 30 / 255, 1e-6), 'tga rle pixels');
    // Header probes
    assert(probeImageDims(png, 'x.png') !== null && probeImageDims(png, 'x.png')![0] === w, 'png dims probe');
  });

  // ------------------------------------------------------- fixtures present?
  const fxCfg = fixtureConfig(cfg);
  const generated = generateFixtures(cfg.fixturesDir);
  logger.info(`fixtures ensured (${generated.length} files under ${cfg.fixturesDir})`);

  // ---------------------------------------------------------- shipped PNGs
  await run('pngAssets', () => {
    interface PngManifestEntry {
      path: string; originalSha256: string; optimizedSha256: string;
      pixelSha256: string; metadataSha256: string; originalBytes: number;
      optimizedBytes: number; width: number; height: number;
      bitDepth: number; colorType: number; hasAlpha: boolean; optimizer: 'harness-zlib' | 'native-catalog'; verified: true;
    }
    const manifestPath = path.join(cfg.root, 'config', 'png-optimization-manifest.json');
    const manifest = readJson<{ version: number; algorithm: string; entries: PngManifestEntry[] }>(manifestPath);
    assert(manifest.version === 2 && manifest.algorithm === 'native-catalog-rgba8+row-filter+deflate-level-9', 'PNG manifest schema and optimizer contract');
    const pngFiles = walkFiles(path.join(cfg.texturesRoot, 'EchelonFX')).filter((file) => file.toLowerCase().endsWith('.png'));
    assert(manifest.entries.length <= pngFiles.length, 'PNG manifest entries are present within the texture tree', `${pngFiles.length} total PNGs / ${manifest.entries.length} tracked entries`);
    const digest = (bytes: Buffer): string => createHash('sha256').update(bytes).digest('hex');
    const catalogHeaderPath = path.join(cfg.shadersRoot, 'EchelonFX', 'Catalogs', 'EchelonFX_LUTCatalog.fxh');
    const catalogHeader = isFile(catalogHeaderPath) ? fs.readFileSync(catalogHeaderPath, 'utf8') : '';
    const seen = new Set<string>();
    let contractVerified = 0;
    for (const entry of manifest.entries) {
      const fullPath = path.resolve(cfg.codebaseRoot, entry.path);
      const relative = path.relative(cfg.codebaseRoot, fullPath).split(path.sep).join('/');
      if (seen.has(relative) || !fullPath.startsWith(`${cfg.codebaseRoot}${path.sep}`) || !isFile(fullPath)) {
        assert(false, `PNG manifest path is unique, contained and present: ${entry.path}`);
        continue;
      }
      seen.add(relative);
      const bytes = fs.readFileSync(fullPath);
      let structureValid = false;
      let metadataSha256 = '';
      let dimensions: [number, number] | null = null;
      try {
        // Fast, full chunk-boundary/CRC validation without inflating multi-MB
        // lens-dirt images on every generic self-test run. The dedicated
        // optimize-png-assets --check job performs full sample reconstruction.
        extractPngColorMetadata(bytes);
        dimensions = probeImageDims(bytes, entry.path);
        const nonIdat: Buffer[] = [];
        let offset = 8;
        while (offset + 12 <= bytes.length) {
          const length = bytes.readUInt32BE(offset);
          const end = offset + 12 + length;
          if (end > bytes.length) throw new Error('truncated PNG chunk');
          const type = bytes.toString('ascii', offset + 4, offset + 8);
          if (type !== 'IDAT') nonIdat.push(bytes.subarray(offset, end));
          offset = end;
          if (type === 'IEND') break;
        }
        metadataSha256 = digest(Buffer.concat(nonIdat));
        const bitDepth = bytes[24];
        const colorType = bytes[25];
        const hasAlpha = colorType === 4 || colorType === 6;
        structureValid = dimensions !== null && offset === bytes.length && bitDepth === entry.bitDepth
          && colorType === entry.colorType && hasAlpha === entry.hasAlpha
          && dimensions[0] === entry.width && dimensions[1] === entry.height
          && metadataSha256 === entry.metadataSha256;
      } catch {
        structureValid = false;
      }
      assert(structureValid, `PNG structure, dimensions and color metadata match manifest: ${entry.path}`);
      if (entry.optimizer === 'native-catalog') {
        assert(entry.path.startsWith('Textures/EchelonFX/LUTs/') && entry.path.toLowerCase().endsWith('.png'), `native catalog optimizer is limited to LUT atlas PNGs: ${entry.path}`);
        // efx_catalog is authoritative for exact generated bytes; its current
        // catalog provenance must embed the hash of this precise atlas file.
        assert(catalogHeader.includes(`gen-sha256 ${digest(bytes)}`), `generated LUT catalog hashes current atlas bytes: ${entry.path}`);
      } else {
        assert(digest(bytes) === entry.optimizedSha256 && bytes.length === entry.optimizedBytes, `PNG optimized bytes match manifest: ${entry.path}`);
      }
      if (structureValid) contractVerified++;
    }
    assert(contractVerified === manifest.entries.length, 'all manifest-tracked PNGs pass structure, format and metadata validation');
    // Catalog-managed custom dirt textures and generated LUT atlas panels are
    // legitimate runtime additions; validate their PNG chunk structure without
    // forcing a full decode on every generic harness self-test.
    const untrackedPngs = pngFiles.filter((file) => !seen.has(path.relative(cfg.codebaseRoot, file).split(path.sep).join('/')));
    let untrackedValid = 0;
    for (const file of untrackedPngs) {
      const bytes = fs.readFileSync(file);
      let valid = false;
      try {
        extractPngColorMetadata(bytes); // scans all chunk boundaries and CRCs
        const dimensions = probeImageDims(bytes, file);
        valid = dimensions !== null && dimensions[0] > 0 && dimensions[1] > 0;
      } catch {
        valid = false;
      }
      assert(valid, `untracked catalog PNG is structurally valid: ${path.relative(cfg.codebaseRoot, file)}`);
      if (valid) untrackedValid++;
    }
    assert(untrackedValid === untrackedPngs.length, 'all dynamically cataloged PNGs are valid');
  });


  await run('EchelonFX generated catalog options', () => {
    const efxShaderRoot = path.join(cfg.shadersRoot, 'EchelonFX');
    const efxTextureRoot = path.join(cfg.texturesRoot, 'EchelonFX');
    const catalogDir = path.join(efxShaderRoot, 'Catalogs');
    const dirtDir = path.join(efxTextureRoot, 'LensDirt');
    const lutDir = path.join(efxTextureRoot, 'LUTs');
    const dirtHeaderPath = path.join(catalogDir, 'EchelonFX_DirtCatalog.fxh');
    const lutHeaderPath = path.join(catalogDir, 'EchelonFX_LUTCatalog.fxh');
    const adaptiveLensPath = path.join(efxShaderRoot, 'Cinematic', 'EchelonFX_AdaptiveLens.fx');
    const colorTonePath = path.join(efxShaderRoot, 'Color', 'EchelonFX_ColorTone.fx');
    const required = [dirtHeaderPath, lutHeaderPath, adaptiveLensPath, colorTonePath, dirtDir, lutDir];
    const missing = required.filter((item) => !fs.existsSync(item));
    assert(missing.length === 0, 'EchelonFX generated catalogs, consumers and runtime asset folders exist', missing.join('; '));
    if (missing.length > 0) return;

    const dirtHeader = fs.readFileSync(dirtHeaderPath, 'utf8');
    const lutHeader = fs.readFileSync(lutHeaderPath, 'utf8');
    const adaptiveLens = fs.readFileSync(adaptiveLensPath, 'utf8');
    const colorTone = fs.readFileSync(colorTonePath, 'utf8');
    assert(dirtHeader.startsWith('/*===============================================================================') &&
      dirtHeader.includes('MIT License') &&
      dirtHeader.includes('EchelonFX | Adaptive Lens | Dirt Texture Catalog'),
      'generated dirt catalog uses the standard licensed EchelonFX header template');
    assert(lutHeader.startsWith('/*===============================================================================') &&
      lutHeader.includes('MIT License') &&
      lutHeader.includes('EchelonFX | Color Tone | LUT Catalog'),
      'generated LUT catalog uses the standard licensed EchelonFX header template');

    const directPngs = (dir: string): string[] => fs.readdirSync(dir, { withFileTypes: true })
      .filter((entry) => entry.isFile() && entry.name.toLowerCase().endsWith('.png'))
      .map((entry) => entry.name);
    const dirtFiles = directPngs(dirtDir);
    const dirtCount = Number(dirtHeader.match(/^#define EFX_CATALOG_DIRT_COUNT (\d+)$/m)?.[1] ?? -1);
    const dirtItems = dirtHeader.match(/^#define EFX_CATALOG_DIRT_ITEMS "([^"]*)"$/m)?.[1];
    const dirtLabels = dirtItems?.split('\\0').filter(Boolean) ?? [];
    assert(dirtFiles.length > 0 && dirtCount === dirtFiles.length,
      'every direct-child LensDirt PNG is represented in the generated dirt catalog',
      String(dirtFiles.length) + ' source PNGs / ' + dirtCount + ' generated entries');
    assert(dirtLabels.length === dirtFiles.length,
      'every discovered dirt PNG contributes a selectable Dirt Texture item',
      String(dirtLabels.length) + ' menu items / ' + dirtFiles.length + ' source PNGs');
    for (const file of dirtFiles) {
      assert(dirtHeader.includes('source = "EchelonFX/LensDirt/' + file + '"'),
        'dirt catalog declares discovered image ' + file);
    }

    const ambientDirtControl = adaptiveLens.split('\n').find((line) => line.includes('uniform int EFX_AL_AmbientDirtTexture'));
    const dirtControl = adaptiveLens.split('\n').find((line) => line.includes('uniform int EFX_AL_DirtTexture'));
    assert(ambientDirtControl?.includes('ui_items = EFX_CATALOG_DIRT_ITEMS') === true,
      'EFX_AL_AmbientDirtTexture consumes the generated dirt options');
    assert(dirtControl?.includes('ui_items = EFX_CATALOG_DIRT_ITEMS') === true,
      'EFX_AL_DirtTexture consumes the generated dirt options');

    const cubeFiles = fs.readdirSync(lutDir, { withFileTypes: true })
      .filter((entry) => entry.isFile() && entry.name.toLowerCase().endsWith('.cube'))
      .map((entry) => entry.name);
    const lutPngs = directPngs(lutDir);
    const cubeStems = new Set(cubeFiles.map((file) => path.basename(file, path.extname(file)).toLowerCase()));
    for (const file of cubeFiles) {
      const stem = path.basename(file, path.extname(file));
      const panel = stem + '.png';
      assert(fs.existsSync(path.join(lutDir, panel)), 'CUBE source ' + file + ' has its generated PNG atlas');
      assert(lutHeader.includes('source = "EchelonFX/LUTs/' + file + '"'),
        'LUT catalog retains direct CUBE source ' + file);
      assert(lutHeader.includes('source = "EchelonFX/LUTs/' + panel + '"'),
        'LUT catalog declares generated PNG atlas ' + panel);
    }
    for (const file of lutPngs) {
      const stem = path.basename(file, path.extname(file));
      if (cubeStems.has(stem.toLowerCase())) continue; // cube-owned PNG output
      const fullPath = path.join(lutDir, file);
      const dims = probeImageDims(fs.readFileSync(fullPath), fullPath);
      if (!dims) continue;
      let isAtlas = false;
      for (let size = 2; size <= 65 && !isAtlas; size++) {
        const columns = Math.ceil(Math.sqrt(size));
        const rows = Math.ceil(size / columns);
        isAtlas = dims[0] === size * columns && dims[1] === size * rows;
      }
      if (!isAtlas) continue; // ordinary PNG artwork is intentionally not a LUT
      assert(lutHeader.includes('source = "EchelonFX/LUTs/' + file + '"'),
        'recognized PNG-only LUT ' + file + ' is declared in the catalog');
    }
    const lutCount = Number(lutHeader.match(/^#define EFX_CATALOG_LUT_PROFILE_COUNT (\d+)$/m)?.[1] ?? -1);
    const lutItems = lutHeader.match(/^#define EFX_CATALOG_LUT_ITEMS "([^"]*)"$/m)?.[1];
    const lutLabels = lutItems?.split('\\0').filter(Boolean) ?? [];
    assert(lutCount > 0 && lutLabels.length === lutCount,
      'each detected LUT profile appears exactly once in the LUT Selection menu',
      String(lutLabels.length) + ' menu items / ' + lutCount + ' profiles');

    const lutControl = colorTone.split('\n').find((line) => line.includes('uniform int EFX_ColorTone_LUTProfile'));
    assert(lutControl?.includes('ui_items = EFX_CATALOG_LUT_ITEMS') === true,
      'EFX_ColorTone_LUTProfile consumes the generated LUT options');
  });

  // ---------------------------------------------------------------- 3. diff
  await run('diff', () => {
    const refDir = path.join(cfg.fixturesDir, 'reference-images');
    const tol = { pixelTolerance: 0.004, maxDeltaTolerance: 0.02, psnrFloor: 42.0, percentOverToleranceLimit: 0.001 };
    const same = compareImages(path.join(refDir, 'ref.png'), path.join(refDir, 'ref_identical.png'), 'srgb', tol);
    assert(same.ok, 'identical images pass', same.reasons.join('; '));
    assert(same.metrics.maxDelta === 0, 'identical images zero delta');
    assert(same.metrics.perceptualDerivativeMean === 0, 'identical images zero perceptual derivative');
    assert(same.metrics.perceptualDerivativeP99 === 0, 'identical images zero perceptual derivative P99');
    const pert = compareImages(path.join(refDir, 'ref.png'), path.join(refDir, 'ref_perturbed.png'), 'srgb', tol,
      path.join(cfg.artifactsDir, 'diffs', 'selftest', 'perturbed_diff.png'));
    // 25/255 code delta in sRGB -> linear delta is expandend by the transfer fn; must exceed tolerances.
    assert(!pert.ok, 'perturbed image fails tolerance', pert.reasons.join('; '));
    assert(pert.metrics.pixelsOverTolerance >= 1, 'perturbed pixel counted over tolerance');
    assert(pert.metrics.perceptualDerivativeMean > 0, 'perturbed image has nonzero perceptual derivative');
    assert(Number.isFinite(pert.metrics.perceptualDerivativeP99) && pert.metrics.perceptualDerivativeP99 >= 0, 'perceptual derivative P99 is bounded and finite');
    assert(pert.diffImage !== undefined && isFile(pert.diffImage), 'diff heat map artifact written');
    // HLG pipeline comparison of the same pair must also be stable (metrics differ but deterministic).
    const pertHlg = compareImages(path.join(refDir, 'ref.png'), path.join(refDir, 'ref_perturbed.png'), 'hlg', tol);
    assert(!pertHlg.ok, 'perturbed image fails in HLG pipeline too');
    // scRGB (linear) comparison
    const pertSc = compareImages(path.join(refDir, 'ref.png'), path.join(refDir, 'ref_perturbed.png'), 'scrgb', tol);
    assert(!pertSc.ok, 'perturbed image fails in scRGB pipeline too');
  });

  // --------------------------------------------------------------- 4. fxlang
  await run('fxlang', () => {
    const minimalPath = path.join(fxCfg.shadersRoot, 'MinimalValid', 'Minimal.fx');
    const text = fs.readFileSync(minimalPath, 'utf8');
    const mod = parseFile(text, minimalPath);
    assert(mod.includes.some((i) => i.path.endsWith('Helper.fxh')), 'include extracted');
    assert(mod.uniforms.some((u) => u.name === 'Intensity'), 'uniform Intensity extracted');
    assert(mod.uniforms.find((u) => u.name === 'Selection')?.annotations.ui_type === 'combo', 'uniform annotation parsed');
    assert(mod.uniforms.find((u) => u.name === 'TimerValue')?.hasSource === true, 'uniform source annotation parsed');
    assert(mod.textures.some((t) => t.name === 'texLUT' && t.source === 'lut.png'), 'texture source extracted');
    assert(mod.textures.some((t) => t.name === 'texBuffer' && t.semantic === 'COLOR'), 'texture semantic extracted');
    assert(mod.samplers.some((s) => s.name === 'samLUT' && s.texture === 'texLUT'), 'sampler texture binding extracted');
    const tech = mod.techniques.find((t) => t.name === 'MinimalValid');
    assert(tech !== undefined && tech.passes.length === 2, 'technique passes extracted');
    assert(tech?.passes[0].entryPoints.some((e) => e.kind === 'vertex' && e.name === 'PostProcessVS'), 'VS entry point extracted');
    assert(tech?.passes[0].entryPoints.some((e) => e.kind === 'pixel' && e.name === 'Pass0'), 'PS entry point extracted');
    assert(tech?.passes[0].renderTargets.includes('texBufferHalf'), 'render target extracted');
    assert(mod.functions.some((f) => f.name === 'Pass1'), 'function extracted');
    // Comment stripping keeps line structure.
    const stripped = stripComments('a // c1\nb /* c2 */ c\nd');
    assert(stripped.split('\n').length === 3, 'stripComments preserves lines');
    assert(stripped.includes('a') && stripped.includes('b') && stripped.includes('c') && stripped.includes('d'), 'stripComments keeps code');
    // LineMapper maps through #line directives.
    const pp = '#line 1 "a.fx"\ncode1\n#line 5 "b.fxh"\ncode2\n';
    const mapper = new LineMapper(pp);
    assert(mapper.resolve(2).file === 'a.fx' && mapper.resolve(2).line === 1, 'mapper file A');
    assert(mapper.resolve(4).file === 'b.fxh' && mapper.resolve(4).line === 5, 'mapper file B');
    // Compound annotation sources: a string literal concatenated with a macro
    // (the SHADERDECK FILMDECK pattern) must survive parsing un-truncated and
    // resolve through the define table like the C preprocessor would.
    const compoundFx = '#define CUST_NEGATIVE_FILENAME "CustomNegative.png"\n'
      + 'texture TexCust < source = "SHADERDECK/LUTs/" CUST_NEGATIVE_FILENAME; > { Width = 16; Height = 16; };\n';
    const compound = parseFile(compoundFx, 'compound.fx');
    const compoundSource = compound.textures.find((t) => t.name === 'TexCust')?.source;
    assert(compoundSource === '"SHADERDECK/LUTs/" CUST_NEGATIVE_FILENAME', 'compound source preserved with quotes');
    const compoundDefines = collectDefines(compoundFx);
    assert(resolveAnnotationString(compoundSource!, compoundDefines) === 'SHADERDECK/LUTs/CustomNegative.png', 'compound source resolved via macro concatenation');
    // Regression (R7): CRLF sources must still yield every object-like
    // define. split('\n') leaves a trailing '\r' per line and '.' does not
    // match '\r', so the define regex used to match nothing at all on
    // CRLF files (bb_ui.fxh, Insane-Shaders, CRT-Royale class).
    const crlfDefines = collectDefines('#define CRLF_VAL "crlf.png"\r\n#define OTHER 2\r\n');
    assert(crlfDefines.get('CRLF_VAL') === '"crlf.png"', 'collectDefines: CRLF object-like define name+value captured');
    assert(crlfDefines.get('OTHER') === '2', 'collectDefines: second CRLF define captured');
    const crlfCont = collectDefines('#define CONT \\\r\n  "joined.png"\r\n');
    assert(crlfCont.get('CONT') === '"joined.png"', 'collectDefines: CRLF line-continuation joined');
    // Macro-led compounds (identifier first, string second) resolve too.
    const macroLed = resolveAnnotationString('PREFIX_MACRO "file.png"', new Map([['PREFIX_MACRO', '"dir/"']]));
    assert(macroLed === 'dir/file.png', 'macro-led concatenation resolved');
    // Plain filenames pass through; single macros resolve; unresolvable ones are unjudgeable.
    assert(resolveAnnotationString('dir/file.png', new Map()) === 'dir/file.png', 'plain source passthrough');
    assert(resolveAnnotationString('LAYER_SOURCE', new Map([['LAYER_SOURCE', '"Layer.png"']])) === 'Layer.png', 'single macro source resolved');
    assert(resolveAnnotationString('LAYER_SOURCE', new Map()) === null, 'unresolvable macro source -> null');
    // Adjacent string-literal concatenation inside a plain value.
    const adjacent = parseFile('texture TexAdj < source = "a" "b"; > { };\n', 'adjacent.fx');
    assert(adjacent.textures.find((t) => t.name === 'TexAdj')?.source === 'ab', 'adjacent string literals concatenated');
    // A compound with an unresolvable macro part is unjudgeable, not a bogus path.
    assert(resolveAnnotationString('"dir/" UNKNOWN_MACRO', new Map()) === null, 'compound with unknown macro -> null');
    // Regression: preprocessor-conditional annotation blocks (#if/#else with a
    // `> = value;` closer in each branch, e.g. OtisFX/CinematicDOF.fx's
    // ManualFocusPlane) leave the inactive branch's annotation content in the
    // RAW text the dependency scanner parses. The parser must keep parsing
    // subsequent declarations and never let top-level string content derail
    // it: the unqualified-declaration branch used to readString-cascade from
    // a string's CLOSING quote to the next opening quote, silently swallowing
    // the remainder of the file (every declaration after the conditional
    // annotation became invisible to dependency/texture analysis).
    const condFx = [
      'uniform float A <',
      '\tui_label = "A";',
      '#if FOO\t\t// comment',
      '\tui_min = 0.000; ui_max = 1.0;',
      '\tui_tooltip = "Depth of focal plane when off.\\nOnly used if disabled.";',
      '> = 0.01;',
      '#else',
      '\tui_min = 0.100; ui_max = 150.00;',
      '\tui_tooltip = "Depth of focal plane when off.\\nOnly used if disabled.";',
      '> = 10.00;',
      '#endif',
      'uniform float B < ui_label = "B"; > = 3.0;',
      'texture TexAfter < source = "after.png"; > { Width = 8; Height = 8; };',
      'technique TAfter { pass P { VertexShader = VS; PixelShader = PS; } }',
    ].join('\n');
    const cond = parseFile(condFx, 'cond.fx');
    assert(cond.uniforms.some((x) => x.name === 'B'), 'declaration after conditional annotations survives');
    assert(cond.textures.some((t) => t.name === 'TexAfter' && t.source === 'after.png'), 'texture after conditional annotations survives');
    assert(cond.techniques.some((t) => t.name === 'TAfter'), 'technique after conditional annotations survives');
    // A top-level string (same remnant shape) must never be peeked as keywords.
    const strayString = parseFile('"leftover string content" ;\nuniform float C < ui_label = "C"; > = 1.0;\n', 'stray.fx');
    assert(strayString.uniforms.some((x) => x.name === 'C'), 'top-level string does not derail parsing');
    // Non-string annotation values keep their raw shape.
    const numeric = parseFile('uniform float X < ui_min = 0.0; ui_max = 1.0; enabled = true; > = 0.5;\n', 'numeric.fx');
    const u = numeric.uniforms.find((x) => x.name === 'X');
    assert(u?.annotations.ui_min === '0.0' && u?.annotations.ui_max === '1.0' && u?.annotations.enabled === 'true', 'numeric/bool annotations raw');
    // State blocks with shift operators must not desync the scanner (the
    // TEX_SIZE(N) macro pattern expands to `Width = BUFFER_WIDTH >> N`).
    const shiftFx = 'texture2D T1 { Width = 800 >> 1; Height = 600; Format = RGBA8; };\n'
      + 'sampler2D S1 { Texture = T1; };\n'
      + 'float4 PS_H(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return tex2D(S1, uv); }\n'
      + 'technique TH { pass { VertexShader = PostProcessVS; PixelShader = PS_H; } }\n';
    const shiftMod = parseFile(shiftFx, 'shift.fx');
    assert(shiftMod.textures.length === 1 && shiftMod.samplers.length === 1 && shiftMod.techniques.length === 1 && shiftMod.functions.length === 1, 'state block with >> keeps scanner in sync');
    assert(shiftMod.textures[0].width === null, 'shift expression width is not a literal number');
    assert(shiftMod.textures[0].widthExpression === '800 >> 1', 'preserve width expression for resource analysis');
    // Namespace bodies are scanned, not skipped: declarations inside
    // namespaces are real declarations (vort_Shaders pattern).
    const nsFx = 'namespace vort {\n'
      + '  texture2D BN < source = "vort_BlueNoise.png"; > { Width = 512; Height = 512; }\n'
      + '  sampler2D SBN { Texture = BN; }\n'
      + '  float4 PS(float4 v : SV_Position) : SV_Target { return 1; }\n'
      + '  technique T_NS { pass { PixelShader = PS; } }\n'
      + '}\n';
    const nsMod = parseFile(nsFx, 'ns.fx');
    assert(nsMod.textures.length === 1 && nsMod.textures[0].source === 'vort_BlueNoise.png', 'namespaced texture extracted');
    assert(nsMod.samplers.length === 1 && nsMod.techniques.length === 1 && nsMod.functions.length === 1, 'namespaced sampler/technique/function extracted');
    // Arithmetic state values (Width = 32*32) are not misread as literals.
    const arith = parseFile('texture2D T2 { Width = 32*32; Height = 1080; };\n', 'arith.fx');
    assert(arith.textures[0].width === null && arith.textures[0].height === 1080, 'arithmetic width not misread as literal');
    assert(arith.textures[0].widthExpression === '32*32', 'preserve arithmetic dimension source');
    const lut3d = parseFile('texture3D Lut { Width = 17; Height = 17; Depth = 17; Format = RGBA8; };\n', 'lut3d.fx');
    assert(lut3d.textures[0].dims === '3D' && lut3d.textures[0].depth === 17 && lut3d.textures[0].depthExpression === '17', 'parse 3D texture depth and descriptor');
    // Macro chains inside compounds resolve transitively.
    const chained = resolveAnnotationString('A B', new Map([['A', '"x-"'], ['B', 'C'], ['C', '"y.png"']]));
    assert(chained === 'x-y.png', 'macro-chain concatenation resolved');
  });

  // ------------------------------------------------------ textureDimensions
  await run('textureDimensions', () => {
    assert(resolveTextureDimensionExpression('BUFFER_WIDTH / 2', 1920, 1080, 1920) === 960, 'resolve half-width texture expression');
    assert(resolveTextureDimensionExpression('BUFFER_HEIGHT / 2', 1920, 1080, 1080) === 540, 'resolve half-height texture expression');
    assert(resolveTextureDimensionExpression('BUFFER_WIDTH >> 1', 1920, 1080, 1920) === 960, 'resolve right-shift texture expression');
    assert(resolveTextureDimensionExpression('(BUFFER_WIDTH / 2) * 0.5', 1920, 1080, 1920) === 480, 'resolve grouped arithmetic expression');
    assert(resolveTextureDimensionExpression('32 * 32', 1920, 1080, 1920) === 1024, 'resolve literal arithmetic');
    assert(resolveTextureDimensionExpression('TEX_SIZE(2)', 1920, 1080, 777) === 777, 'unknown function falls back safely');
    assert(resolveTextureDimensionExpression('BUFFER_WIDTH / 0', 1920, 1080, 777) === 777, 'division by zero falls back safely');
    assert(resolveTextureDimensionExpression('-1', 1920, 1080, 777) === 777, 'non-positive size falls back safely');
  });

  // ----------------------------------------------------------------- 5. deps
  await run('deps', () => {
    const groups = discoverGroups(fxCfg);
    const minimal = groups.find((g) => g.name === 'MinimalValid');
    assert(minimal !== undefined, 'MinimalValid group discovered');
    const graph = buildDependencyGraph(minimal!, fxCfg.effectSearchPaths, fxCfg.textureSearchPaths);
    assert(graph.includes.some((i) => i.endsWith('Helper.fxh')), 'Helper.fxh include resolved');
    assert(graph.missingIncludes.length === 0, 'no missing includes for MinimalValid');
    const lut = resolveTexture('lut.png', fxCfg.textureSearchPaths);
    assert(lut !== null && lut.endsWith('lut.png'), 'lut.png texture resolved');
    const broken = groups.find((g) => g.name === 'BrokenKitchen');
    const graphB = buildDependencyGraph(broken!, fxCfg.effectSearchPaths, fxCfg.textureSearchPaths);
    assert(graphB.missingIncludes.some((m) => m.include === 'DoesNotExist.fxh'), 'missing include detected');
    assert(graphB.textures.some((t) => t.source === 'missing_hazard_texture.png' && t.resolved === null), 'missing texture detected');
  });

  // ------------------------------------------------------ 5b. header coverage
  await run('headerCoverage', () => {
    // Synthetic tree: header-only package, one covered header, one orphan,
    // one documented non-FX data-file exclusion.
    // sandboxDir is a transient dir that may not exist yet on a fresh checkout.
    fs.mkdirSync(cfg.sandboxDir, { recursive: true });
    const tmp = fs.mkdtempSync(path.join(cfg.sandboxDir, 'selftest-cov-'));
    try {
      const pkg = path.join(tmp, 'Pkg');
      fs.mkdirSync(pkg, { recursive: true });
      fs.writeFileSync(path.join(pkg, 'covered.fxh'), '// covered\n');
      fs.writeFileSync(path.join(pkg, 'orphan.fxh'), '// orphan\n');
      fs.writeFileSync(path.join(pkg, 'data.fxh'), '; INI data, not FX\n');
      const synthCfg = {
        ...cfg,
        shadersRoot: tmp,
        config: {
          ...cfg.config,
          coverage: { headerExclusions: [{ group: 'Pkg', file: 'Pkg/data.fxh', reason: 'not FX code' }] },
        },
      } as typeof cfg;
      const group: GroupInfo = { name: 'Pkg', dir: pkg, effectFiles: [], presetFiles: [] };
      // Header-only directories are discoverable groups (never silently invisible).
      const groups = discoverGroups(synthCfg);
      const synthGroup = groups.find((g) => g.name === 'Pkg');
      assert(synthGroup !== undefined && synthGroup.effectFiles.length === 0, 'header-only dir discovered as group');
      // Coverage computation: covered + excluded honored, orphan reported.
      const coveredRel = new Set(['Pkg/covered.fxh']);
      const uncovered = computeUncoveredHeaders(synthCfg, group, coveredRel);
      assert(uncovered.length === 1 && uncovered[0] === 'Pkg/orphan.fxh', 'only the orphan is uncovered');
      // Without the exclusion, the data file is uncovered too.
      const noExclusionCfg = { ...synthCfg, config: { ...synthCfg.config, coverage: { headerExclusions: [] } } } as typeof cfg;
      const uncoveredAll = computeUncoveredHeaders(noExclusionCfg, group, coveredRel);
      assert(uncoveredAll.length === 2, 'exclusion removed -> data file uncovered');
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });

  // ------------------------------------------------------------- 6. numerics
  await run('numerics', () => {
    const unit = `#line 1 "synthetic.fx"
float4 PS(float4 vpos : SV_Position) : SV_Target
{
        float x = 1.0 / 0;
        float y = log(0.0);
        float z = pow(-2.0, 0.5);
        float w = pow(2.0, 0.5);
        float3 n = normalize(float3(0, 0, 0));
        float3 m = normalize(float3(1, 0, 0));
        float a = sqrt(-1.0);
        float b = asin(1.5);
        float c = acos(-2.0);
        float d = exp(100.0);
        float e = 1.0 / max(0.001, 0.5);
        float f = 4.0 / 2.0;
        float g = 7.0 / 3.0;
        return float4(x+y+z+w+n.x+m.x+a+b+c+d+e+f+g, 0, 0, 1);
}
`;
    const findings = analyzeUnit({ unitName: 'synthetic.fx', preprocessed: unit, scenario: {} as never, scenarioName: 'test' });
    const rules = new Set(findings.map((f) => f.rule));
    assert(rules.has('NUMERIC-DIV-BY-LITERAL-ZERO'), 'div by literal zero detected');
    assert(rules.has('NUMERIC-LOG-NONPOSITIVE'), 'log(0) detected');
    assert(rules.has('NUMERIC-POW-NEGATIVE-BASE'), 'pow(-2, 0.5) detected');
    assert(rules.has('NUMERIC-NORMALIZE-ZERO-VECTOR'), 'normalize(zero) detected');
    assert(!rules.has('NUMERIC-POW-NEGATIVE-BASE') || !findings.some((f) => f.rule === 'NUMERIC-POW-NEGATIVE-BASE' && f.snippet.includes('pow(2.0')), 'pow(2,0.5) not flagged');
    assert(!findings.some((f) => f.rule === 'NUMERIC-DIV-BY-LITERAL-ZERO' && (f.snippet.includes('/ 2.0') || f.snippet.includes('/ 3.0') || f.snippet.includes('max(0.001'))), 'safe divisions not flagged');
    assert(rules.has('NUMERIC-SQRT-NEGATIVE'), 'sqrt(-1) detected');
    assert(rules.has('NUMERIC-INVERSE-TRIG-DOMAIN'), 'asin/acos domain detected');
    assert(rules.has('NUMERIC-EXP-OVERFLOW'), 'exp(100) overflow detected');
    // Location mapping: findings must map back to synthetic.fx line 3..14 via #line.
    const divFinding = findings.find((f) => f.rule === 'NUMERIC-DIV-BY-LITERAL-ZERO');
    assert(divFinding !== undefined && divFinding.file === 'synthetic.fx', 'finding mapped to original file');
    assert(divFinding !== undefined && divFinding.snippet.includes('1.0 / 0'), 'finding snippet comes from its indexed source line');
  });

  // ----------------------------------------------------------- 7. portability
  await run('portability', () => {
    const unit = `#line 1 "port.fx"
texture2D tA : COLOR;
storage2D sA;
sampler2D smp { Texture = tA; };
float4 PS(float4 vpos : SV_Position) : SV_Target
{
        float4 g = tex2DgatherR(smp, float2(0.5, 0.5));
        int bits = 5 & 3;
        return g + bits;
}
void CS0(uint3 tid : SV_DispatchThreadID)
{
        discard;
}
technique TCS { pass { ComputeShader = CS0<8,8,1>; } }
`;
    const findings = analyzeUnit({ unitName: 'port.fx', preprocessed: unit, scenario: {} as never, scenarioName: 'test' });
    const rules = new Set(findings.map((f) => f.rule));
    assert(rules.has('PORT-SM4-GATHER'), 'gather SM4 rule fires');
    assert(rules.has('PORT-SM4-BITWISE'), 'bitwise SM4 rule fires');
    assert(rules.has('PORT-STORAGE-OBJECT'), 'storage object rule fires');
    assert(rules.has('PORT-COMPUTE-PASS'), 'compute pass rule fires');
    assert(rules.has('PORT-DISCARD-IN-COMPUTE'), 'discard in compute rule fires');

    // Regression: a division (or any bitwise-class operator) inside a forced
    // [unroll] loop is NOT a texture sample; the unroll rule must stay silent.
    const unrollUnit = `#line 1 "unroll.fx"
float4 PS(float4 vpos : SV_Position) : SV_Target
{
        float acc = 0.0;
        [unroll]
        for (int i = 0; i < 16; ++i)
        {
                acc += (acc + 1.0) / 2.0;
                acc %= 7.0;
        }
        return float4(acc, 0, 0, 1);
}
technique T { pass { PixelShader = PS; } }
`;
    const unrollFindings = analyzeUnit({ unitName: 'unroll.fx', preprocessed: unrollUnit, scenario: {} as never, scenarioName: 'test' })
      .filter((f) => f.rule === 'PORT-UNROLL-SAMPLE-LOOP');
    assert(unrollFindings.length === 0, 'division/modulo inside [unroll] loop is not a texture sample', JSON.stringify(unrollFindings.map((f) => f.message)));
  });

  // ------------------------------------------------------- 7b. compile args
  await run('compileArgs', () => {
    // Every target must compile with its OWN renderer id (the API being
    // compiled for), not the scenario default: renderer-conditional fallback
    // branches (_COMPUTE_SUPPORTED, _BITWISE_SUPPORTED, D3D9/D3D10 paths) are
    // only actually compiled when __RENDERER__ matches the target API.
    const scenario = { ...cfg.config.runtimeDefaults };
    const base = {
      sandboxShadersRoot: '/sandbox/Shaders',
      effectFile: 'Pkg/Effect.fx',
      includePaths: [],
      scenario,
      scenarioName: 'default',
      compilerOutputDir: '/tmp/unused',
      timeoutMs: 60000,
      targetName: '',
    } as never as Parameters<typeof buildArgs>[0];
    // Contract: --renderer always equals the target's configured renderer.
    for (const [name, t] of Object.entries(cfg.targets.targets)) {
      const args = buildArgs({ ...base, targetName: name, target: t });
      const idx = args.indexOf('--renderer');
      assert(idx >= 0, `--renderer present for ${name}`);
      const wanted = '0x' + parseRendererHex(t.renderer).toString(16);
      assert(args[idx + 1] === wanted, `renderer for ${name}: expected ${wanted}, got ${args[idx + 1]}`);
    }
    // Spot-check the known API encodings (crosire/reshade source).
    const spot: Record<string, string> = {
      'd3d9-sm30': '0x9000',
      'd3d10-sm40': '0xa000',
      'd3d11-sm50': '0xb000',
      'd3d12-sm66': '0xc000',
    };
    for (const [name, wanted] of Object.entries(spot)) {
      const t = cfg.targets.targets[name];
      assert(t !== undefined, `target ${name} configured`);
      const args = buildArgs({ ...base, targetName: name, target: t });
      assert(args[args.indexOf('--renderer') + 1] === wanted, `${name} renderer ${wanted}`);
    }
    const gl = cfg.targets.targets['opengl-glsl'];
    const glArgs = buildArgs({ ...base, targetName: 'opengl-glsl', target: gl });
    assert(glArgs[glArgs.indexOf('--renderer') + 1] === '0x14600', 'opengl renderer 0x14600 (0x10000|4<<12|6<<8)');
    const vk = cfg.targets.targets['vulkan-spirv'];
    const vkArgs = buildArgs({ ...base, targetName: 'vulkan-spirv', target: vk });
    assert(vkArgs[vkArgs.indexOf('--renderer') + 1] === '0x423000', 'vulkan renderer 0x423000 (0x20000|VK_MAKE_API_VERSION(1,3,0))');
    const dxbc = cfg.targets.targets['d3d11-sm50'];
    const profiledArgs = buildArgs({
      ...base, targetName: 'd3d11-sm50', target: dxbc,
      entryPointProfilePath: '/tmp/echelonfx-entry-points.json',
    });
    const profileIdx = profiledArgs.indexOf('--profile-entry-points');
    assert(profileIdx >= 0 && profiledArgs[profileIdx + 1] === '/tmp/echelonfx-entry-points.json',
      'optional entry-point profile path is passed to the native compiler');
  });

  // --------------------------------------------------------------- 8. promote
  await run('promote', () => {
    const a = 'line1\nline2\nline3\nline4\n';
    const b = 'line1\nline2-changed\nline3\nline4\nline5\n';
    const d = unifiedDiff(a, b, 'a/f.txt', 'b/f.txt');
    assert(d.includes('--- a/f.txt') && d.includes('+++ b/f.txt'), 'diff headers');
    assert(d.includes('-line2') && d.includes('+line2-changed'), 'diff changed line');
    assert(d.includes('+line5'), 'diff added line');
    assert(!d.includes('-line1') && !d.includes('+line1'), 'diff context preserved');
    const same = unifiedDiff(a, a, 'a/f.txt', 'b/f.txt');
    assert(same === '', 'identical files produce empty diff');

    // Regression (found promoting two Glaymare fixes 2 lines apart): changes
    // whose context windows would overlap or touch must be merged into one
    // hunk — separate hunks claim shared old lines and `git apply` rejects
    // them ("patch does not apply"). Verified against git for gaps 1..7.
    const hunkRanges = (diff: string): { start: number; count: number }[] =>
      [...diff.matchAll(/^@@ -(\d+),(\d+) \+\d+,\d+ @@$/gm)].map((m) => ({ start: parseInt(m[1], 10), count: parseInt(m[2], 10) }));
    const noOverlap = (diff: string): boolean => {
      const ranges = hunkRanges(diff);
      return ranges.every((r, i) => i === 0 || ranges[i - 1].start + ranges[i - 1].count <= r.start);
    };
    for (let gap = 1; gap <= 7; gap++) {
      const ctxA = Array.from({ length: 40 }, (_, n) => `ctx${n}`).join('\n');
      const filler = Array.from({ length: gap }, (_, n) => `gap${n}`).join('\n');
      const oldText = `${ctxA}\nCHANGE_A\n${filler}\nCHANGE_B\n${ctxA}\n`;
      const newText = `${ctxA}\nchange_a\n${filler}\nchange_b\n${ctxA}\n`;
      const diff = unifiedDiff(oldText, newText, 'a/f.txt', 'b/f.txt');
      assert(noOverlap(diff), `hunk old-side ranges never overlap (gap ${gap}): ${diff.split('\n').filter((l) => l.startsWith('@@')).join(' | ')}`);
      if (gap <= 6) {
        assert(hunkRanges(diff).length === 1, `changes <= 2*CTX apart merge into one hunk (gap ${gap})`);
      } else {
        assert(hunkRanges(diff).length === 2, `changes > 2*CTX apart stay separate hunks (gap ${gap})`);
      }
    }
    // git itself must accept the produced patch (reference implementation).
    const probe = spawnSync('git', ['--version'], { stdio: 'ignore' });
    if (probe.error) {
      logger.info('  note: git not available — skipping git-apply cross-check');
    } else {
      const dir = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'harness-diff-'));
      try {
        const oldText = Array.from({ length: 40 }, (_, n) => `ctx${n}`).join('\n') + '\n';
        const gap = Array.from({ length: 2 }, (_, n) => `gap${n}`).join('\n');
        fs.writeFileSync(path.join(dir, 'f.txt'), `${oldText}CHANGE_A\n${gap}\nCHANGE_B\n${oldText}`);
        const diff = unifiedDiff(
          `${oldText}CHANGE_A\n${gap}\nCHANGE_B\n${oldText}`,
          `${oldText}change_a\n${gap}\nchange_b\n${oldText}`,
          'a/f.txt', 'b/f.txt',
        );
        fs.writeFileSync(path.join(dir, 'p.patch'), diff);
        const applied = spawnSync('git', ['-C', dir, 'apply', '--check', 'p.patch'], { encoding: 'utf8' });
        assert(applied.status === 0, `git apply accepts the merged-hunk patch (exit ${applied.status}: ${applied.stderr})`);
      } finally {
        fs.rmSync(dir, { recursive: true, force: true });
      }
    }

    // --------------------------------------------------------------------
    // Non-git patch applier (parseUnifiedPatch + applyUnifiedPatch).
    // Regression: the previous fallback applier rebuilt each target file from
    // its hunk bodies alone — every line outside a hunk was dropped, so each
    // `promote --apply` truncated the promoted file to its changed regions.
    // Round-trip property: apply(diff(a,b), a) === b, byte-exact.
    const roundTrip = (aText: string, bText: string, label: string) => {
      const patch = unifiedDiff(aText, bText, 'a/f.fx', 'b/f.fx');
      const sections = parseUnifiedPatch(patch);
      assert(sections.length === 1 && sections[0].bPath === 'b/f.fx', `${label}: one section parsed`);
      const out = applyUnifiedPatch(aText, sections[0].hunks);
      assert(out === bText, `${label}: round-trip is byte-exact`, `out=${JSON.stringify(out.slice(0, 200))}`);
    };
    roundTrip('a\nb\nc\n', 'a\nB\nc\n', 'single hunk LF');
    roundTrip(
      Array.from({ length: 60 }, (_, n) => `line ${n}`).join('\r\n') + '\r\n',
      Array.from({ length: 60 }, (_, n) => (n === 30 ? `LINE 30 changed` : `line ${n}`)).join('\r\n') + '\r\n',
      'CRLF file round-trip',
    );
    roundTrip('x\ny\nz', 'x\ny\nz\nw', 'no trailing newline, append');
    roundTrip('head\n' + Array.from({ length: 50 }, (_, n) => `m${n}`).join('\n') + '\n\ntail\n',
      'head\n' + Array.from({ length: 50 }, (_, n) => (n === 25 ? 'M25' : `m${n}`)).join('\n') + '\n\ntail\n',
      'multi-region single-file (two hunks)');
    // File creation from /dev/null.
    {
      const patch = unifiedDiff('', 'new content\nline2\n', '/dev/null', 'b/new.fx');
      const sections = parseUnifiedPatch(patch);
      assert(sections.length === 1 && sections[0].hunks[0].aCount === 0 && sections[0].hunks[0].bStart === 1, 'creation hunk has empty old side');
      assert(applyUnifiedPatch(null, sections[0].hunks) === 'new content\nline2\n', 'creation applies to empty base');
    }
    // Ambiguous body line: a removed line whose content starts with '--' must
    // not terminate the hunk or be treated as a file header.
    {
      const aText = 'keep0\n--weird\nkeep1\n';
      const bText = 'keep0\nkept\nkeep1\n';
      const patch = unifiedDiff(aText, bText, 'a/f.fx', 'b/f.fx');
      const sections = parseUnifiedPatch(patch);
      assert(sections.length === 1 && sections[0].hunks.length === 1, 'ambiguous --- body line stays inside its hunk');
      assert(applyUnifiedPatch(aText, sections[0].hunks) === bText, 'ambiguous --- body line round-trips');
    }
    // Context mismatch must throw (never write corrupted output).
    {
      const patch = unifiedDiff('a\nb\nc\n', 'a\nB\nc\n', 'a/f.fx', 'b/f.fx');
      const sections = parseUnifiedPatch(patch);
      let threw = false;
      try { applyUnifiedPatch('a\nXDIFFERENT\nc\n', sections[0].hunks); } catch { threw = true; }
      assert(threw, 'context mismatch throws instead of writing garbage');
    }
    // End-to-end regression mirroring the corruption: a 3-hunk patch applied to
    // the full original must preserve the untouched majority of the file.
    {
      const aText = Array.from({ length: 300 }, (_, n) => `orig ${n}`).join('\n') + '\n';
      const bLines = aText.split('\n');
      bLines[10] = 'EDIT 10'; bLines[150] = 'EDIT 150'; bLines[290] = 'EDIT 290';
      const bText = bLines.join('\n');
      const out = applyUnifiedPatch(aText, parseUnifiedPatch(unifiedDiff(aText, bText, 'a/f.fx', 'b/f.fx'))[0].hunks);
      assert(out === bText, '3-hunk patch preserves all non-hunk lines', `len(out)=${out.length}`);
      assert(out.split('\n').length === 301, '3-hunk patch does not truncate the file');
    }
  });

  // ---------------------------------------------------------- 9. integration
  await run('configFxcKey', () => {
    // The documented compiler-path key `paths.reshadeFxc` (docs/CONFIG.md)
    // must be the key the resolver reads. Regression oracle for the cycle-5
    // fix: the resolver previously read a misspelled `reshaeFxc` key, so the
    // documented key was silently dead and every custom compiler path fell
    // back to the default location.
    const dir = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'harness-cfg-'));
    try {
      const cfgDir = path.join(dir, 'config');
      fs.mkdirSync(cfgDir, { recursive: true });
      const markerRel = 'tools/bin/custom-fxc';
      const harnessConfig = {
        schemaVersion: 1,
        paths: {
          shadersRoot: '../../../Shaders',
          texturesRoot: '../../../Textures',
          sandbox: 'sandbox',
          reports: 'reports',
          artifacts: 'artifacts',
          fixtures: 'fixtures',
          reshadeFxc: markerRel,
        },
      };
      fs.writeFileSync(path.join(cfgDir, 'harness.config.json'), JSON.stringify(harnessConfig));
      for (const sat of ['targets.json', 'stress-scenarios.json', 'perf-thresholds.json', 'warnings-allowlist.json']) {
        fs.writeFileSync(path.join(cfgDir, sat), JSON.stringify(sat === 'targets.json' ? { targets: {} } : sat === 'stress-scenarios.json' ? { scenarios: [] } : {}));
      }
      const resolved = loadConfigs(path.join(cfgDir, 'harness.config.json'));
      assert(resolved.fxcPath === path.resolve(dir, markerRel),
        `documented paths.reshadeFxc key resolves the compiler path`, resolved.fxcPath);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  await run('promoteApplyBinding', () => {
    // Review-to-apply binding (cycle-5 hardening): `promote --apply` must
    // refuse to apply a freshly computed change set that differs from the
    // most recent reviewed package for the same run, because applying it
    // would silently revert production edits made after the review. --force
    // overrides and records a waiver.
    const dir = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'harness-promote-'));
    try {
      const prod = path.join(dir, 'prod');
      const sb = path.join(dir, 'sandbox');
      fs.mkdirSync(path.join(prod, 'Shaders'), { recursive: true });
      fs.mkdirSync(path.join(sb, 'Shaders'), { recursive: true });
      fs.writeFileSync(path.join(prod, 'Shaders', 'G.fx'), 'a\nb\nc\n');
      fs.writeFileSync(path.join(sb, 'Shaders', 'G.fx'), 'a\nB\nc\n');
      fs.mkdirSync(path.join(prod, 'Textures'), { recursive: true });
      fs.writeFileSync(path.join(prod, 'Textures', '.keep'), '');
      const gates = [{ gate: 'compile.requiredTargets', status: 'pass', required: true, detail: '' }];
      const base = {
        prodShadersRoot: path.join(prod, 'Shaders'),
        prodTexturesRoot: path.join(prod, 'Textures'),
        sandboxShadersRoot: path.join(sb, 'Shaders'),
        sandboxTexturesRoot: path.join(sb, 'Textures'),
        runId: 'run1',
        group: 'G',
        gates: gates as never,
        force: false,
        outRoot: dir,
        apply: false,
        prodRepoRoot: prod, // mirrors cmdPromote (codebase root), which the non-git applier joins patch paths against
      };
      const prior = [{ file: 'Shaders/G.fx', status: 'modified' }];
      // Matching prior change set: applies.
      const okApply = buildPromotionPackage({ ...base, apply: true, priorChangedFiles: prior });
      assert(okApply.ok && okApply.applied, 'matching reviewed change set applies');
      // Mismatching prior change set: refuses without --force.
      fs.writeFileSync(path.join(prod, 'Shaders', 'G.fx'), 'a\nb\nc\n');
      const refuse = buildPromotionPackage({ ...base, apply: true, priorChangedFiles: [{ file: 'Shaders/other.fx', status: 'modified' }] });
      assert(!refuse.ok && !refuse.applied, 'mismatching reviewed change set refuses to apply', refuse.reason);
      assert((refuse.reason ?? '').includes('differs from the most recent reviewed package'), 'refusal explains the binding');
      // --force overrides and records a waiver.
      const forced = buildPromotionPackage({ ...base, apply: true, force: true, priorChangedFiles: [{ file: 'Shaders/other.fx', status: 'modified' }] });
      assert(forced.ok && forced.applied, '--force overrides the binding');
      assert((forced.waiver ?? []).some((w) => w.includes('review-to-apply binding')), 'binding override recorded as waiver');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  await run('integration-minimal', async () => {
    const groups = discoverGroups(fxCfg);
    const minimal = groups.find((g) => g.name === 'MinimalValid')!;
    const result = await runPipeline(fxCfg, logger, minimal, defaultOpts(), {
      command: 'selftest-validate', goldens: false, stress: false, benchmark: false, visual: false, permutations: false,
    });
    assert(result.exitCode === EXIT_OK, `MinimalValid passes all gates (exit=${result.exitCode}, overall=${result.overall})`,
      readJson0(fxCfg, result.runId));
  });

  await run('integration-broken', async () => {
    const groups = discoverGroups(fxCfg);
    const broken = groups.find((g) => g.name === 'BrokenKitchen')!;
    const result = await runPipeline(fxCfg, logger, broken, defaultOpts(), {
      command: 'selftest-validate', goldens: false, stress: false, benchmark: false, visual: false, permutations: false,
    });
    assert(result.exitCode === EXIT_FAILURES, `BrokenKitchen fails gates (exit=${result.exitCode})`);
    const reportPath = path.join(fxCfg.reportsDir, 'latest', 'BrokenKitchen.json');
    const report = readJson<{ static: { findings: { rule: string; allowlisted?: boolean }[] }; gates: { gate: string; status: string }[]; compile: { requiredTargetsFailed: string[] } }>(reportPath);
    const rules = new Set(report.static.findings.filter((f) => !f.allowlisted).map((f) => f.rule));
    const manifest = readJson<{ expectedStaticRules: string[]; expectedGatesFailed: string[] }>(
      path.join(fxCfg.shadersRoot, 'BrokenKitchen', 'manifest.json'));
    for (const rule of manifest.expectedStaticRules) {
      assert(rules.has(rule), `expected rule fired: ${rule}`, `found: ${[...rules].join(', ')}`);
    }
    const failedGates = new Set(report.gates.filter((g) => g.status === 'fail').map((g) => g.gate));
    for (const g of manifest.expectedGatesFailed) {
      assert(failedGates.has(g), `expected gate failed: ${g}`, `failed gates: ${[...failedGates].join(', ')}`);
    }
    assert(report.compile.requiredTargetsFailed.length > 0, 'compile errors surfaced on required targets');
  });

  await run('integration-stress-colorspaces', async () => {
    // Keep in lockstep with config/stress-scenarios.json -> effectLimitByGroup:
    // the cap must cover every EchelonFX production effect (22: 21 user-facing
    // effects plus the non-image Framework effect).
    assert(fxCfg.stress.effectLimitByGroup?.EchelonFX === 22,
      'per-group stress cap includes all twenty-two EchelonFX production effects');
    const groups = discoverGroups(fxCfg);
    const minimal = groups.find((g) => g.name === 'MinimalValid')!;
    const result = await runPipeline(fxCfg, logger, minimal, { ...defaultOpts(), scenario: ['color-space-permutations'] }, {
      command: 'selftest-stress', goldens: false, stress: true, benchmark: false, visual: false, permutations: false,
    });
    assert(result.exitCode === EXIT_OK, `MinimalValid survives sRGB/scRGB/HLG stress (exit=${result.exitCode})`);
  });

  // ----------------------------------------------------------------- 10. cli
  await run('cli', async () => {
    const { main } = await import('./cli.ts');
    const codeUnknown = await main(['bogus-command']);
    assert(codeUnknown === 2, `unknown command exits 2 (got ${codeUnknown})`);
    const codeNoGroup = await main(['validate', 'NoSuchGroup']);
    assert(codeNoGroup === 2, `unknown group exits 2 (got ${codeNoGroup})`);
    const codeBadSub = await main(['version', 'bogus-arg']);
    assert(codeBadSub === 2, `unknown version argument exits 2 (got ${codeBadSub})`);
    const codeBadBackupArg = await main(['backup', 'bogus-arg']);
    assert(codeBadBackupArg === 2, `unknown backup argument exits 2 (got ${codeBadBackupArg})`);
  });

  // ------------------------------------------------------- 11. zip (backup format)
  await run('resources', () => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'harness-memory-plan-'));
    try {
      const plan = planCompileConcurrency(root, 2);
      assert(plan.requested === 2 && plan.selected >= 1 && plan.selected <= 2, 'memory-aware concurrency respects explicit worker cap');
      assert(plan.budgetBytes > 0 && plan.estimatedWorkerBytes >= 192 * 1024 * 1024, 'memory plan uses conservative worker floor and finite budget');
      const mockRuns = [
        { target: 't', effect: 'e.fx', scenario: 's', ok: true, exitCode: 0, durationMs: 1, diagnostics: [], backend: 'b', peakRssBytes: 128 * 1024 * 1024 },
        { target: 't', effect: 'f.fx', scenario: 's', ok: true, exitCode: 0, durationMs: 1, diagnostics: [], backend: 'b' },
      ] satisfies CompileRun[];
      assert(recordCompilerMemorySamples(root, mockRuns) === 1, 'memory history persists only measured compiler processes');
      const nextPlan = planCompileConcurrency(root, 3);
      assert(nextPlan.estimateSource === 'history-p90', 'subsequent runs use observed peak-RSS history');
      assert(nextPlan.selected <= 3, 'adaptive memory scheduler still respects requested hard ceiling');
      const profilePath = path.join(root, 'native-peak.json');
      fs.writeFileSync(profilePath, JSON.stringify({ peakRssBytes: 321 * 1024 * 1024, peakCommitBytes: 400 * 1024 * 1024 }));
      assert(readWindowsPeakRss(profilePath) === 321 * 1024 * 1024, 'Windows native profiler peak-working-set report parses exact byte counts');
      assert(readWindowsPeakCommit(profilePath) === 400 * 1024 * 1024, 'Windows native profiler peak private-commit report parses exact byte counts');
      fs.writeFileSync(profilePath, '{invalid');
      assert(readWindowsPeakRss(profilePath) === undefined, 'invalid Windows profiler reports fall back safely');
    } finally { fs.rmSync(root, { recursive: true, force: true }); }
    const catalogCandidates = toolCandidates(cfg.root, 'efx_catalog');
    assert(catalogCandidates[0]?.endsWith(path.join('Shaders', 'EchelonFX', 'Tools', process.platform === 'win32' ? 'efx_catalog.exe' : 'efx_catalog')),
      'catalog resolver prefers the canonical EchelonFX-shipped tool path');
    const source = 'float a = pow(x, 2.0);\nfloat b = tex2D(s, uv).r;\nfloat c = helper(a);\n';
    const index = new LexicalIndex(source, new Set([...MATH_INTRINSICS, ...SAMPLE_INTRINSICS]));
    const mathHits = scanCode(source, MATH_INTRINSICS, index);
    const sampleHits = scanCode(source, SAMPLE_INTRINSICS, index);
    assert(mathHits.some((h) => h.kind === 'call' && h.name === 'pow') && !mathHits.some((h) => h.kind === 'call' && h.name === 'helper'), 'shared lexical index stores only analyzer-relevant call families');
    assert(sampleHits.some((h) => h.kind === 'call' && h.name === 'tex2D') && index.lineStarts.length === 4, 'shared lexical index reuses sample calls and line starts');
    const nestedSource = 'float z = tex2D(s, saturate(uv + pow(tex2D(s, uv2).r, 2.0)));';
    const nestedIndex = new LexicalIndex(nestedSource, new Set([...MATH_INTRINSICS, ...SAMPLE_INTRINSICS]));
    for (const wanted of [MATH_INTRINSICS, SAMPLE_INTRINSICS]) {
      assert(JSON.stringify(scanCode(nestedSource, wanted)) === JSON.stringify(scanCode(nestedSource, wanted, nestedIndex)), 'shared index preserves query-specific nested-call suppression');
    }
    const padded = `prefix();\n${nestedSource}\nsuffix();`;
    const paddedIndex = new LexicalIndex(padded, new Set([...MATH_INTRINSICS, ...SAMPLE_INTRINSICS]));
    const offset = padded.indexOf(nestedSource);
    assert(JSON.stringify(paddedIndex.scanRange(offset, offset + nestedSource.length, SAMPLE_INTRINSICS)) === JSON.stringify(scanCode(nestedSource, SAMPLE_INTRINSICS)), 'range queries reuse absolute token positions with relative offsets');
  });

  await run('phaseProfiler', async () => {
    const profiler = new PhaseProfiler();
    profiler.measure('sync-phase', () => { let sum = 0; for (let i = 0; i < 1000; i++) sum += i; return sum; });
    await profiler.measureAsync('async-phase', async () => Promise.resolve(true));
    profiler.measure('sync-phase', () => 1);
    const snapshot = profiler.snapshot();
    assert(snapshot.phases['sync-phase']?.samples === 2, 'phase profiler aggregates repeated samples');
    assert(snapshot.phases['async-phase']?.samples === 1, 'phase profiler records asynchronous stages');
    assert(snapshot.phases['sync-phase']?.p90Ms >= snapshot.phases['sync-phase']?.medianMs, 'phase percentiles are ordered');
    assert(snapshot.totalMeasuredMs >= 0 && Object.keys(snapshot.phases).length === 2, 'phase profile is serializable and bounded to observed phases');
  });

  await run('zip', async () => {
    // CRC-32 known-answer test (IEEE 802.3 check value).
    assert(crc32(Buffer.from('123456789', 'ascii')) === 0xcbf43926, 'crc32 published check value');
    // DOS date clamping (the DOS epoch starts at 1980).
    const dos = dosDateTime(new Date(1970, 0, 1, 0, 0, 0));
    assert(((dos.date >> 9) + 1980) === 1980, 'dosDateTime clamps year to 1980');

    // Round-trip: text, empty, deep path, UTF-8 name, and deterministic
    // xorshift32 pseudo-random data (exercises the STORE fallback for
    // incompressible payloads) plus an all-byte-values payload.
    const rnd = Buffer.alloc(4096);
    let seed = 0x9e3779b9;
    for (let i = 0; i < rnd.length; i++) {
      seed ^= (seed << 13) >>> 0; seed >>>= 0;
      seed ^= seed >>> 17;
      seed ^= (seed << 5) >>> 0; seed >>>= 0;
      rnd[i] = seed & 0xff;
    }
    const allBytes = Buffer.alloc(256);
    for (let i = 0; i < 256; i++) allBytes[i] = i;
    const entries: ZipEntryInput[] = [
      { path: 'Shaders/Group/Effect.fx', data: Buffer.from('technique T { pass { } }', 'utf8'), mode: 0o755 },
      { path: 'Shaders/Group/empty.txt', data: Buffer.alloc(0) },
      { path: 'Textures/deep/nested/dir/tex.png', data: allBytes },
      { path: 'Shaders/Gr\u00fc\u00dfe/\u6587\u4ef6.fx', data: Buffer.from('utf8 name', 'utf8') },
      { path: 'Shaders/Group/random.bin', data: rnd },
      { path: 'Shaders/Group/compressible.txt', data: Buffer.alloc(2048, 0x41) },
      { path: 'Textures/already-compressed.png', data: Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), Buffer.alloc(2048, 0x41)]) },
      { path: 'archives/already-compressed.xz', data: Buffer.concat([Buffer.from([0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]), Buffer.alloc(2048, 0x41)]) },
    ];
    const archive = zipCreate(entries, { date: new Date(2024, 4, 5, 6, 7, 8) });
    const readBack = zipRead(archive);
    assert(readBack.length === entries.length, `all entries read back (got ${readBack.length})`);
    const byPath = new Map(readBack.map((e) => [e.path, e]));
    for (const e of entries) {
      const r = byPath.get(e.path);
      assert(r !== undefined, `entry present: ${e.path}`);
      if (!r) continue;
      const expectedData = typeof e.data === 'function' ? e.data() : e.data;
      assert(r.data.equals(expectedData ?? Buffer.alloc(0)), `entry data byte-identical: ${e.path}`);
      if (e.mode !== undefined) assert(r.mode === e.mode, `POSIX mode preserved: ${e.path} (${r.mode?.toString(8)})`);
    }
    const stored = byPath.get('Shaders/Group/random.bin');
    assert(stored !== undefined && stored.method === 0, `incompressible data stored verbatim (method ${stored?.method})`);
    const deflated = byPath.get('Shaders/Group/compressible.txt');
    assert(deflated !== undefined && deflated.method === 8, `compressible data deflated (method ${deflated?.method})`);
    const pngStored = byPath.get('Textures/already-compressed.png');
    assert(pngStored !== undefined && pngStored.method === 0, `PNG signature bypasses redundant compression (method ${pngStored?.method})`);
    const xzStored = byPath.get('archives/already-compressed.xz');
    assert(xzStored !== undefined && xzStored.method === 0, `XZ signature bypasses redundant compression (method ${xzStored?.method})`);

    // Lazy entries are read one at a time by the file-descriptor writer; this
    // bounds backup memory to the largest current source file, not the tree.
    const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'harness-zip-lazy-'));
    const lazyZipPath = path.join(tempDir, 'lazy.zip');
    let lazyReads = 0;
    const lazyFd = fs.openSync(lazyZipPath, 'w');
    try {
      const result = zipWriteFd(lazyFd, [{ path: 'lazy/source.txt', data: () => { lazyReads++; return Buffer.from('lazy bytes'); } }]);
      assert(result.count === 1 && result.bytes > 0, 'streaming writer returns entry and byte counts');
    } finally {
      fs.closeSync(lazyFd);
    }
    try {
      const lazyReadBack = zipRead(fs.readFileSync(lazyZipPath));
      assert(lazyReads === 1, 'lazy payload reader invoked exactly once');
      assert(lazyReadBack.length === 1 && lazyReadBack[0].data.toString('utf8') === 'lazy bytes', 'lazy streaming payload round-trips');
    } finally {
      fs.rmSync(tempDir, { recursive: true, force: true });
    }

    // Production writer: streaming file source, disk-backed central directory,
    // forced ZIP64 end records, streaming extraction and CRC verification.
    const streamDir = fs.mkdtempSync(path.join(os.tmpdir(), 'harness-zip-stream-'));
    const sourcePath = path.join(streamDir, 'payload.cube');
    const archivePath = path.join(streamDir, 'streamed.zip');
    const extractPath = path.join(streamDir, 'restored.cube');
    const cubePayload = Buffer.from(('LUT_3D_SIZE 17\n' + '0.1 0.2 0.3\n').repeat(8192), 'utf8');
    fs.writeFileSync(sourcePath, cubePayload);
    try {
      const streamed = await zipWriteFileStreaming(archivePath, [
        { path: 'Textures/LUTs/test.cube', sourcePath, mode: 0o644 },
      ], { date: new Date(2025, 0, 1), forceZip64: true, compressionLevel: 9 });
      const streamedEntries = [];
      for await (const entry of zipIterFileEntries(archivePath)) streamedEntries.push(entry);
      assert(streamed.count === 1 && streamed.bytes === fs.statSync(archivePath).size, 'streaming ZIP writer reports exact archive size');
      assert(streamedEntries.length === 1 && streamedEntries[0].path === 'Textures/LUTs/test.cube', 'streamed ZIP64 central directory enumerates entry');
      await zipExtractFile(archivePath, streamedEntries[0], extractPath);
      assert(fs.readFileSync(extractPath).equals(cubePayload), 'streaming ZIP64 extraction is byte-identical and CRC-verified');
      assert(streamed.deflatedBytes > 0 && streamed.bytes < cubePayload.length, 'level-9 streaming DEFLATE reduces text LUT payload');
    } finally {
      fs.rmSync(streamDir, { recursive: true, force: true });
    }

    // Unsafe / malformed entry paths rejected at write time.
    for (const bad of ['', 'Shaders\\Backslash.fx', '/absolute.fx', 'C:/drive.fx', 'a/../b.fx', 'a/./b.fx']) {
      let threw = false;
      try {
        zipCreate([{ path: bad, data: Buffer.alloc(1) }]);
      } catch {
        threw = true;
      }
      assert(threw, `unsafe entry path rejected: '${bad}'`);
    }

    // Corruption detection: flip a byte inside the first entry's payload
    // (local header 30B + 23B name => data begins at offset 53).
    const corrupt = Buffer.from(archive);
    corrupt[60] ^= 0xff;
    let threw = false;
    try {
      zipRead(corrupt);
    } catch {
      threw = true;
    }
    assert(threw, 'payload corruption detected (CRC-32 / deflate validation)');

    // Structural rejection: garbage and truncated archives.
    threw = false;
    try {
      zipRead(Buffer.alloc(64, 0x41));
    } catch {
      threw = true;
    }
    assert(threw, 'garbage buffer rejected');
    threw = false;
    try {
      zipRead(archive.subarray(0, 10));
    } catch {
      threw = true;
    }
    assert(threw, 'truncated archive rejected');

    // External cross-check with Info-ZIP when installed (honestly skipped
    // otherwise); validates our writer against the reference implementation.
    const probe = spawnSync('unzip', ['-v'], { stdio: 'ignore' });
    if (probe.error) {
      logger.info('  note: unzip not installed — skipping Info-ZIP cross-check');
    } else {
      const dir = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'harness-zip-'));
      try {
        const file = path.join(dir, 'crosscheck.zip');
        fs.writeFileSync(file, archive);
        const t = spawnSync('unzip', ['-t', file], { encoding: 'utf8' });
        assert(t.status === 0, `Info-ZIP validates the archive (exit ${t.status}: ${t.stdout ?? t.stderr})`);
      } finally {
        fs.rmSync(dir, { recursive: true, force: true });
      }
    }
  });

  // ------------------------------------------- 12. versionMarker (run tracking)
  await run('versionMarker', () => {
    const root = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'harness-marker-'));
    try {
      let st = getVersionMarkerState(root);
      assert(st.current === null && st.files.length === 0, 'fresh root has no marker');

      let b = bumpVersionMarker(root);
      assert(b.version === 1 && path.basename(b.file) === 'version-1', 'first execution records version-1');
      assert(fs.statSync(b.file).size === 0, 'marker file is exactly 0 bytes');
      assert(getVersionMarkerState(root).current === 1, 'state reads version-1');

      b = bumpVersionMarker(root);
      assert(b.version === 2, 'second execution records version-2');
      st = getVersionMarkerState(root);
      assert(st.current === 2 && st.files.length === 1, 'exactly one marker remains (previous replaced)');

      // Stray markers (e.g. after a partial revert) collapse to the highest.
      fs.writeFileSync(path.join(root, 'version-3'), '');
      fs.writeFileSync(path.join(root, 'version-9'), '');
      st = getVersionMarkerState(root);
      assert(st.current === 9 && st.files.length === 3, 'highest stray marker detected');
      setVersionMarker(root, 4);
      st = getVersionMarkerState(root);
      assert(st.current === 4 && st.files.length === 1, 'setVersionMarker replaces all markers with one');

      // sync raises to the backup version but never lowers.
      assert(syncVersionMarker(root, 2).changed === false, 'sync never lowers the marker');
      assert(getVersionMarkerState(root).current === 4, 'marker unchanged after lowering sync');
      const s = syncVersionMarker(root, 12);
      assert(s.changed && s.version === 12, 'sync raises the marker to the backup version');

      // Invalid versions rejected.
      for (const bad of [0, -1, 1.5]) {
        let threw = false;
        try {
          setVersionMarker(root, bad as number);
        } catch {
          threw = true;
        }
        assert(threw, `invalid marker version rejected: ${bad}`);
      }

      // Freshness contract: marker >= latest backup, or no backups yet.
      const backup = { version: 12, file: '/x/reshade-shaders-v12-20250101-000000.zip' };
      assertMarkerNotBehind(12, backup); // equal is fresh
      assertMarkerNotBehind(13, backup); // ahead is fresh
      assertMarkerNotBehind(null, null); // no backups is fresh
      let behind: CodebaseBehindError | null = null;
      try {
        assertMarkerNotBehind(11, backup);
      } catch (err) {
        behind = err as CodebaseBehindError;
      }
      assert(behind !== null, 'behind marker throws CodebaseBehindError');
      assert(behind !== null && behind.markerVersion === 11 && behind.backupVersion === 12, 'error carries both versions');
      assert(
        behind !== null && behind.message.includes('CODEBASE BEHIND') && behind.message.includes('restore'),
        'error explains the restore workflow',
      );
      behind = null;
      try {
        assertMarkerNotBehind(null, backup);
      } catch (err) {
        behind = err as CodebaseBehindError;
      }
      assert(behind !== null, 'missing marker with an existing backup throws');
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  });

  // ------------------------------------------------ 13. backup (versioned archives)
  await run('backup', async () => {
    const root = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'harness-backup-'));
    try {
      // A minimal "production" tree to archive.
      fs.mkdirSync(path.join(root, 'Shaders', 'Group'), { recursive: true });
      fs.mkdirSync(path.join(root, 'Textures'), { recursive: true });
      const fxBytes = Buffer.from('technique T { pass { } }', 'utf8');
      const texBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);
      fs.writeFileSync(path.join(root, 'Shaders', 'Group', 'A.fx'), fxBytes);
      fs.writeFileSync(path.join(root, 'Textures', 't.png'), texBytes);

      // A minimal source tree: production content, selected repository
      // metadata and Harness source are archived; generated run outputs are not.
      const H = (...segs: string[]) => path.join(root, 'qa', 'integrations', 'reshade', ...segs);
      const rootFiles = new Map([
        ['.gitattributes', 'text=auto\\n'],
        ['.gitignore', 'Backups/\\n'],
        ['LICENSE', 'license fixture\\n'],
        ['README.md', '# EchelonFX fixture\\n'],
        ['.github/workflows/shader-harness.yml', 'name: shader-harness\\n'],
      ]);
      for (const [relative, content] of rootFiles) {
        const absolute = path.join(root, relative);
        fs.mkdirSync(path.dirname(absolute), { recursive: true });
        fs.writeFileSync(absolute, content);
      }
      // The QA framework itself is part of the recovery set; generated
      // runtime location contents are not.
      fs.mkdirSync(path.join(root, 'qa', 'core'), { recursive: true });
      fs.mkdirSync(path.join(root, 'qa', 'locations', 'backups'), { recursive: true });
      fs.writeFileSync(path.join(root, 'qa', 'qa.json'), '{"harness":"fixture"}');
      fs.writeFileSync(path.join(root, 'qa', 'core', 'harness.js'), 'qa runtime source');
      fs.writeFileSync(path.join(root, 'qa', 'locations', 'backups', '.gitignore'), 'runtime state ignored\\n');
      fs.writeFileSync(path.join(root, 'qa', 'locations', 'backups', 'generated.json'), 'runtime state');
      const harnessBytes = Buffer.from('export {}; // harness source', 'utf8');
      fs.mkdirSync(H('tools', 'harness', 'src'), { recursive: true });
      fs.writeFileSync(H('tools', 'harness', 'src', 'backup.ts'), harnessBytes);
      if (process.platform !== 'win32') fs.chmodSync(H('tools', 'harness', 'src', 'backup.ts'), 0o755);
      fs.writeFileSync(H('.gitignore'), 'sandbox/\n');
      fs.mkdirSync(H('config'), { recursive: true });
      fs.writeFileSync(H('config', 'harness.config.json'), '{}');
      fs.mkdirSync(H('reports', 'latest'), { recursive: true });
      fs.writeFileSync(H('reports', 'latest', 'G.json'), '{}');
      fs.mkdirSync(H('sandbox', 'working'), { recursive: true });
      fs.writeFileSync(H('sandbox', 'working', 'run.json'), 'junk');
      fs.mkdirSync(H('artifacts', 'logs'), { recursive: true });
      fs.writeFileSync(H('artifacts', 'logs', 'run.log'), 'junk');
      fs.mkdirSync(H('reports', 'history'), { recursive: true });
      fs.writeFileSync(H('reports', 'history', 'old.json'), 'junk');

      const cfg2 = structuredClone(cfg) as ResolvedConfig;
      cfg2.codebaseRoot = root;
      cfg2.shadersRoot = path.join(root, 'Shaders');
      cfg2.texturesRoot = path.join(root, 'Textures');
      cfg2.sandboxDir = path.join(root, 'qa', 'integrations', 'reshade', 'sandbox');
      cfg2.reportsDir = path.join(root, 'qa', 'integrations', 'reshade', 'reports');
      cfg2.artifactsDir = path.join(root, 'qa', 'integrations', 'reshade', 'artifacts');
      cfg2.fixturesDir = path.join(root, 'qa', 'integrations', 'reshade', 'fixtures');
      // Self-test isolation: the ambient production config may carry an
      // explicit backup.dir (or revertingSandbox override) pointing at the
      // real archive location. The synthetic tree below must exercise the
      // default in-repo resolution path, so neutralize any ambient backup
      // routing before resolving - otherwise this suite is environment-
      // dependent (a configured backup.dir made it resolve - and nearly
      // write - into the production archive directory).
      cfg2.config = { ...cfg2.config, backup: {} };

      // Plain environments (no sibling upload/) back up inside the repo, and
      // resolution must not create the directory as a side effect.
      const dirInfo = resolveBackupDir(cfg2);
      assert(!dirInfo.revertingSandbox, 'plain environment detected');
      assert(dirInfo.dir === path.join(root, 'Backups'), `in-repo backup dir (got ${dirInfo.dir})`);
      assert(!fs.existsSync(dirInfo.dir), 'resolveBackupDir is side-effect free (lazy creation)');

      // First backup: no marker existed, so this execution is recorded as version-1.
      const t0 = new Date(2025, 0, 2, 3, 4, 5);
      const b1 = await createBackup(cfg2, { now: t0 });
      assert(b1.fileName === 'reshade-shaders-v1-20250102-030405.zip', `archive named marker+timestamp (got ${b1.fileName})`);
      assert(b1.version === 1 && b1.removedOldest.length === 0, 'first backup archives the codebase');
      assert(
        b1.counts.shaders === 1 && b1.counts.textures === 1
          && b1.counts.harness === 6 && b1.counts.repository === rootFiles.size && b1.counts.markers === 1,
        `archive counts breakdown (got ${JSON.stringify(b1.counts)})`,
      );
      assert(b1.entries === 14, `first backup includes production trees, Harness, repository metadata and marker (got ${b1.entries})`);
      const roundTrip = zipRead(fs.readFileSync(b1.zipPath));
      const byPath = new Map(roundTrip.map((e) => [e.path, e]));
      const afx = byPath.get('Shaders/Group/A.fx');
      const tpng = byPath.get('Textures/t.png');
      assert(afx !== undefined && afx.data.equals(fxBytes), 'shader bytes preserved in archive');
      assert(tpng !== undefined && tpng.data.equals(texBytes), 'texture bytes preserved in archive');
      const hsrc = byPath.get('qa/integrations/reshade/tools/harness/src/backup.ts');
      assert(hsrc !== undefined && hsrc.data.equals(harnessBytes), 'harness source bytes preserved in archive');
      if (process.platform !== 'win32') assert(hsrc?.mode === 0o755, `executable mode preserved in backup (${hsrc?.mode?.toString(8)})`);
      assert(byPath.has('qa/qa.json') && byPath.has('qa/core/harness.js') && byPath.has('qa/locations/backups/.gitignore') && !byPath.has('qa/locations/backups/generated.json'), 'QA framework sources and location guards are archived; generated location data is excluded');
      assert(byPath.has('qa/integrations/reshade/.gitignore') && byPath.has('qa/integrations/reshade/config/harness.config.json') && !byPath.has('qa/integrations/reshade/reports/latest/G.json'), 'harness source/config retained while regenerable latest reports are omitted');
      for (const relative of rootFiles.keys()) {
        assert(byPath.has(relative), `full backup retains repository source entry: ${relative}`);
      }
      assert(!byPath.has('qa/integrations/reshade/sandbox/working/run.json'), 'transient sandbox working area excluded');
      assert(!byPath.has('qa/integrations/reshade/artifacts/logs/run.log'), 'transient artifacts/logs excluded');
      assert(!byPath.has('qa/integrations/reshade/reports/history/old.json'), 'transient reports/history excluded');
      const markerEntry = byPath.get('version-1');
      assert(markerEntry !== undefined && markerEntry.data.length === 0, '0-byte version marker archived at the archive root');

      // Same-second name collision is refused (retry gets a new timestamp).
      let threw = false;
      try {
        await createBackup(cfg2, { now: t0 });
      } catch {
        threw = true;
      }
      assert(threw, 'same-second duplicate archive refused');
      const b2 = await createBackup(cfg2, { now: new Date(2025, 0, 2, 3, 4, 6) });
      assert(b2.version === 1, 'manual backups do not advance the marker');
      let all = listBackups(path.join(root, 'Backups'));
      assert(all.length === 2 && all[1].time === '030406', 'archives listed and sorted');

      // Retention cap: at most keepMax archives, oldest removed first.
      cfg2.config.backup = { keepMax: 5 };
      for (let i = 0; i < 8; i++) {
        await createBackup(cfg2, { now: new Date(2025, 0, 2, 3, 5, i) });
      }
      all = listBackups(path.join(root, 'Backups'));
      assert(all.length === 5, `retention cap enforced (got ${all.length})`);
      assert(all[0].time === '030503' && all[4].time === '030507', 'oldest removed, newest kept');

      // Restore: corrupt + delete production/harness/marker files, then
      // restore the latest archive over them.
      fs.writeFileSync(path.join(root, 'Shaders', 'Group', 'A.fx'), 'corrupted');
      fs.rmSync(path.join(root, 'Textures', 't.png'));
      fs.writeFileSync(path.join(root, 'README.md'), 'corrupted root metadata');
      fs.writeFileSync(path.join(root, 'qa', 'core', 'harness.js'), 'corrupted QA runtime');
      fs.rmSync(path.join(root, '.github', 'workflows', 'shader-harness.yml'));
      if (process.platform !== 'win32') fs.chmodSync(H('tools', 'harness', 'src', 'backup.ts'), 0o644);
      fs.writeFileSync(H('tools', 'harness', 'src', 'backup.ts'), 'corrupted');
      fs.rmSync(path.join(root, 'version-1'));
      const r = await restoreLatestBackup(cfg2);
      assert(r.filesRestored === 14, `restore rewrites all production, Harness, repository and marker entries (got ${r.filesRestored})`);
      assert(fs.readFileSync(path.join(root, 'Shaders', 'Group', 'A.fx')).equals(fxBytes), 'corrupted shader restored byte-identical');
      assert(fs.readFileSync(path.join(root, 'Textures', 't.png')).equals(texBytes), 'deleted texture restored');
      assert(fs.readFileSync(path.join(root, 'qa', 'core', 'harness.js'), 'utf8') === 'qa runtime source', 'corrupted QA runtime source restored');
      assert(fs.readFileSync(path.join(root, 'README.md'), 'utf8') === rootFiles.get('README.md'), 'corrupted root README restored');
      assert(fs.readFileSync(path.join(root, '.github', 'workflows', 'shader-harness.yml'), 'utf8') === rootFiles.get('.github/workflows/shader-harness.yml'), 'deleted GitHub Actions workflow restored');
      assert(fs.readFileSync(H('tools', 'harness', 'src', 'backup.ts')).equals(harnessBytes), 'corrupted harness source restored byte-identical');
      if (process.platform !== 'win32') assert((fs.statSync(H('tools', 'harness', 'src', 'backup.ts')).mode & 0o777) === 0o755, 'restore reapplies executable mode');
      let ms = getVersionMarkerState(root);
      assert(ms.current === 1 && ms.files.length === 1, `restore leaves exactly one marker at the backup version (got ${JSON.stringify(ms)})`);
      assert(fs.statSync(ms.files[0]).size === 0, 'restored marker is 0 bytes');

      // Freshness guard end-to-end: newer backup + reverted marker => refusal.
      const fresh = assertCodebaseFresh(cfg2);
      assert(fresh.markerVersion === 1 && fresh.latestBackup?.version === 1, 'fresh state reported');
      bumpVersionMarker(root); // version-2 (a completed harness run)
      await createBackup(cfg2, { now: new Date(2025, 0, 2, 3, 9, 0) }); // v2 archive
      setVersionMarker(root, 1); // simulate the environment reverting the tree
      let behind: CodebaseBehindError | null = null;
      try {
        assertCodebaseFresh(cfg2);
      } catch (err) {
        behind = err as CodebaseBehindError;
      }
      assert(behind !== null && behind.backupVersion === 2, 'reverted marker (v1) vs newer backup (v2) refused');
      let refused = false;
      try {
        await prepareSandbox(cfg2, { name: 'G', dir: cfg2.shadersRoot, effectFiles: [], presetFiles: [] }, 'guard_probe');
      } catch (err) {
        refused = err instanceof CodebaseBehindError;
      }
      assert(refused, 'prepareSandbox refuses to create sandbox files on a reverted codebase');

      // The documented recovery workflow clears the refusal.
      const r2 = await restoreLatestBackup(cfg2);
      assert(r2.markerVersion === 2, 'restore re-aligns the marker to the backup version');
      ms = getVersionMarkerState(root);
      assert(ms.current === 2 && ms.files.length === 1, 'restore leaves exactly one marker, strays removed');
      assertCodebaseFresh(cfg2); // must not throw

      // Group-scoped backups: name scheme disjoint from full archives; the
      // archive carries only Shaders/<Group> (+ Textures/<Group> when present),
      // qa/integrations/reshade/ and the marker; restore-latest ignores them; group restore
      // touches only the group's trees and never the Harness or the marker.
      const groupInfo: GroupInfo = {
        name: 'Group',
        dir: path.join(root, 'Shaders', 'Group'),
        effectFiles: [path.join(root, 'Shaders', 'Group', 'A.fx')],
        presetFiles: [],
      };
      const gb1 = await createGroupBackup(cfg2, groupInfo, { now: new Date(2025, 0, 2, 3, 10, 0) });
      assert(gb1.fileName.startsWith('reshade-shaders-Group-v'), `group archive named group+marker+stamp (got ${gb1.fileName})`);
      assert(!BACKUP_NAME_RE.test(gb1.fileName), 'group archive name is not a full-archive name');
      const gparsed = parseGroupBackupName(gb1.fileName);
      assert(gparsed !== null && gparsed.group === 'Group' && gparsed.version === 2, `group archive name parses (got ${JSON.stringify(gparsed)})`);
      assert(parseGroupBackupName('reshade-shaders-v95-20250101-000000.zip') === null, 'full archive name is not a group-archive name');
      assert(gb1.counts.shaders === 1 && gb1.counts.textures === 0 && gb1.counts.harness === 6 && gb1.counts.markers === 1, `group archive counts (got ${JSON.stringify(gb1.counts)})`);
      const gEntries = zipRead(fs.readFileSync(gb1.zipPath));
      const gPaths = new Set(gEntries.map((e) => e.path));
      assert(gPaths.has('Shaders/Group/A.fx'), 'group archive contains the group shader');
      assert(!gPaths.has('Textures/t.png'), 'group archive excludes other groups\' textures');
      assert(![...gPaths].some((p) => p.startsWith('Shaders/') && !p.startsWith('Shaders/Group/')), 'group archive excludes other groups\' shaders');
      assert(gPaths.has('version-2') && gPaths.has('qa/qa.json') && gPaths.has('qa/integrations/reshade/tools/harness/src/backup.ts'), 'group archive carries Harness + marker');
      assert(latestBackup(path.join(root, 'Backups'))?.version === 2, 'latestBackup ignores group archives');
      assert(assertCodebaseFresh(cfg2).latestBackup?.version === 2, 'freshness guard unaffected by group archives');
      for (let i = 0; i < 7; i++) {
        await createGroupBackup(cfg2, groupInfo, { now: new Date(2025, 0, 2, 3, 11, i) });
      }
      const gList = listGroupBackups(path.join(root, 'Backups'));
      assert(gList.length === 5, `retention cap enforced (got ${gList.length})`);
      assert(gList[0].time === '031102' && gList[4].time === '031106', 'group retention prunes oldest first');
      // One folder-wide pool: the newer group archives evicted the older full
      // archives, and the folder never holds more than keepMax zip files.
      assert(listBackups(path.join(root, 'Backups')).length === 0, 'newer group archives evicted older full archives (single folder-wide pool)');
      assert(
        fs.readdirSync(path.join(root, 'Backups')).filter((f) => f.endsWith('.zip')).length === 5,
        'folder holds at most keepMax zip files total',
      );
      fs.writeFileSync(path.join(root, 'Shaders', 'Group', 'A.fx'), 'corrupted');
      fs.writeFileSync(H('tools', 'harness', 'src', 'backup.ts'), 'corrupted-harness');
      const markerBefore = getVersionMarkerState(root);
      const gr = await restoreLatestGroupBackup(cfg2, 'Group');
      assert(gr.filesRestored === 1, `group restore writes back only the group's files (got ${gr.filesRestored})`);
      assert(gr.harnessAndMarkerSkipped > 0, 'group restore skips qa/integrations/reshade/marker entries');
      assert(fs.readFileSync(path.join(root, 'Shaders', 'Group', 'A.fx')).equals(fxBytes), 'group restore rewrites the group shader byte-identical');
      fs.writeFileSync(path.join(root, 'qa', 'core', 'harness.js'), 'corrupted QA runtime');
      assert(fs.readFileSync(path.join(root, 'qa', 'core', 'harness.js'), 'utf8') === 'corrupted QA runtime', 'group restore leaves QA runtime untouched');
      assert(fs.readFileSync(H('tools', 'harness', 'src', 'backup.ts')).equals(Buffer.from('corrupted-harness', 'utf8')), 'group restore leaves Harness untouched');
      const markerAfter = getVersionMarkerState(root);
      assert(markerAfter.current === markerBefore.current && markerAfter.files.length === markerBefore.files.length, 'group restore never touches the version marker');

      // Single-location policy: every archive lives exactly once — in the
      // resolved vault. An outside-root vault (configured backup.dir) never
      // leaks copies into the project tree: no mirror directory, no flat
      // upload-root publication, no duplicate folders.
      const outerVault = path.join(root, 'outer-vault');
      const inRepoVault = path.join(root, 'Backups');
      const inRepoBefore = fs.readdirSync(inRepoVault).sort().join(',');
      const cfg4 = structuredClone(cfg2) as ResolvedConfig;
      cfg4.config = { ...cfg4.config, backup: { keepMax: 2, dir: outerVault } };
      const mb = await createBackup(cfg4, { now: new Date(2025, 0, 2, 3, 12, 0) });
      assert(mb.zipPath === path.join(outerVault, mb.fileName), 'archive stored in the configured vault');
      assert(mb.removedOldest.length === 0, 'fresh vault has no retention pruning');
      assert(fs.readdirSync(inRepoVault).sort().join(',') === inRepoBefore, 'single location: no visibility copies in the project tree');
      fs.rmSync(outerVault, { recursive: true, force: true });

      // Command layer: version status and manual backup exit cleanly.
      assert(cmdVersion(cfg2, logger, false) === EXIT_OK, 'version command exits 0 when fresh');
      assert(await cmdBackup(cfg2, logger, {}) === EXIT_OK, 'backup command exits 0');
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }

    // Reverting-sandbox detection: a writable sibling upload/ directory moves
    // backups out of the revert-prone tree (the managed-sandbox layout).
    const outer = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'harness-sbx-'));
    try {
      fs.mkdirSync(path.join(outer, 'upload'), { recursive: true });
      fs.mkdirSync(path.join(outer, 'codebase', 'Shaders'), { recursive: true });
      fs.writeFileSync(path.join(outer, 'codebase', 'Shaders', 'A.fx'), 'x');
      const cfg3 = structuredClone(cfg) as ResolvedConfig;
      // This case tests the auto-detection path itself; an ambient explicit
      // backup.dir is first-match-wins and would shortcut it (and resolve at
      // the production archive store). Neutralize it for the synthetic tree.
      cfg3.config = { ...cfg3.config, backup: {} };
      cfg3.codebaseRoot = path.join(outer, 'codebase');
      cfg3.shadersRoot = path.join(outer, 'codebase', 'Shaders');
      cfg3.texturesRoot = path.join(outer, 'codebase', 'Textures');
      fs.mkdirSync(cfg3.texturesRoot, { recursive: true });
      fs.writeFileSync(path.join(cfg3.texturesRoot, 't.png'), 'x');
      fs.mkdirSync(path.join(outer, 'codebase', 'qa', 'integrations', 'reshade', 'tools'), { recursive: true });
      fs.writeFileSync(path.join(outer, 'codebase', 'qa', 'integrations', 'reshade', 'tools', 'x.ts'), 'x');
      const d = resolveBackupDir(cfg3);
      assert(d.revertingSandbox, 'reverting-sandbox environment detected');
      assert(d.dir === path.join(outer, 'upload', 'Backups'), `backups stored under upload/ (got ${d.dir})`);
      const b = await createBackup(cfg3, { now: new Date(2025, 0, 2, 3, 4, 5) });
      assert(b.zipPath.startsWith(path.join(outer, 'upload')), 'archive persisted outside the revert-prone tree');
      assert(b.counts.harness === 1 && b.counts.markers === 1, `reverting-sandbox archive also carries Harness + marker (got ${JSON.stringify(b.counts)})`);
      const sbxTrip = zipRead(fs.readFileSync(b.zipPath));
      assert(sbxTrip.some((e) => e.path === 'qa/integrations/reshade/tools/x.ts') && sbxTrip.some((e) => e.path === 'version-1'), 'harness file and marker present in the upload-area archive');
    } finally {
      fs.rmSync(outer, { recursive: true, force: true });
    }

    // Drift guard: HARNESS_BACKUP_EXCLUDES must mirror the real
    // qa/integrations/reshade/.gitignore exactly, so archives always cover the harness source
    // state that git tracks and never the transient outputs git ignores.
    const giPath = path.join(cfg.root, '.gitignore');
    assert(isFile(giPath), `real qa/integrations/reshade/.gitignore found at ${giPath}`);
    const gi = fs.readFileSync(giPath, 'utf8')
      .split(/\r?\n/)
      .map((l) => l.trim())
      .filter((l) => l.length > 0 && !l.startsWith('#'))
      .sort();
    const expected = [...HARNESS_BACKUP_EXCLUDES].sort();
    assert(
      expected.length === gi.length && expected.every((v, i) => v === gi[i]),
      `HARNESS_BACKUP_EXCLUDES mirrors qa/integrations/reshade/.gitignore (excludes [${expected.join(', ')}], gitignore [${gi.join(', ')}])`,
    );
    assert(isExcludedHarnessPath('tools/native/reshade-fxc/effect_codegen_dxbc.obj'), 'backup excludes native .obj build intermediates');
    assert(isExcludedHarnessPath('tools/bin/glslang/lib/libglslang.a'), 'backup excludes static .a build libraries');
    assert(isExcludedHarnessPath('reports/runtime-gpu-smoke.json'), 'backup excludes generated root runtime-gpu reports');
    assert(isExcludedHarnessPath('comp.spv') && isExcludedHarnessPath('tools/cache/frag.spv'), 'backup excludes root and nested loose SPIR-V outputs');
    assert(isExcludedHarnessPath('tests/regression/goldens/EchelonFX.json.bak'), 'backup excludes inactive regression golden backups');
    assert(!isExcludedHarnessPath('tests/regression/goldens/EchelonFX.json'), 'backup retains the active regression golden');
    assert(isExcludedHarnessPath('reports/latest/EchelonFX.json'), 'backup omits regenerable reports/latest');
    assert(isExcludedHarnessPath('tests/regression/goldens/_root.last-run.json'), 'backup omits generated last-run regression snapshots');
    assert(isExcludedHarnessPath('artifacts/logs/run.log') && isExcludedHarnessPath('scratch.tmp') && isExcludedHarnessPath('nested/.cache/x'), 'backup omits transient artifacts, logs and scratch files');
    assert(isExcludedHarnessPath('tmp/root-scratch') && isExcludedHarnessPath('.cache/root-index') && isExcludedHarnessPath('node_modules/pkg/index.js'), 'root-level **/ cache and temp globs match zero parent directories');
    assert(isExcludedHarnessPath('nested/Thumbs.db') && isExcludedHarnessPath('nested/.DS_Store'), 'bare operating-system metadata names are excluded at every depth');
    assert(isTransientEchelonFxPath('tmp/old.fx') && isTransientEchelonFxPath('Catalogs/stale.fxh.bak') && isTransientEchelonFxPath('.cache/index'), 'EchelonFX filter recognizes temporary directories and file suffixes');
    assert(!isTransientEchelonFxPath('Core/EchelonFX_Framework.fx') && !isTransientEchelonFxPath('LUTs/EFX_CoolCinema_33.cube') && !isTransientEchelonFxPath('Tools/efx_catalog.exe'), 'EchelonFX filter retains runtime sources, LUTs and shipped tools');
    assert(isExcludedHarnessPath('tools/native/efx_catalog/efx_catalog.exe') && isExcludedHarnessPath('tools/native/efx_catalog/efx_catalog'), 'backup omits exact native catalog build outputs');
    assert(!isExcludedHarnessPath('tools/native/efx_catalog/efx_catalog.c'), 'backup retains catalog C source beside its excluded binary');
    assert(!isExcludedHarnessPath('tools/native/efx_texresize/efx_texresize.c'), 'backup retains texture-resizer C source beside its excluded binary');
    assert(isExcludedHarnessPath('tools/native/vkexec/obj/vulkan-1.def'), 'backup omits generated Vulkan import-definition intermediate');
    assert(isExcludedHarnessPath('tools/bin/reshade-fxc.exe'), 'backup omits duplicate legacy Windows compiler copy');
    assert(isExcludedHarnessPath('tools/bin/win32-x64/efx_catalog.exe') && isExcludedHarnessPath('tools/bin/win32-x64/efx_texresize.exe'), 'backup omits duplicate Windows catalog tools');
    assert(isExcludedHarnessPath('tools/bin/linux-x64/efx_catalog') && isExcludedHarnessPath('tools/bin/linux-x64/efx_texresize') && isExcludedHarnessPath('tools/bin/linux-x64/reshade-fxc'), 'backup omits duplicate staged Linux native tools');
    assert(!isExcludedHarnessPath('tools/bin/efx_catalog') && !isExcludedHarnessPath('tools/bin/efx_texresize'), 'backup retains platform-specific Linux catalog tools when no Linux copy ships with EchelonFX');
    assert(isOptionalGpuRuntimePath('tools/bin/lavapipe/libvulkan_lvp.so') && isOptionalGpuRuntimePath('tools/bin/spirv-tools/spirv-val'), 'optional software-GPU and SPIR-V tools are recognized separately');

    // Exercise the archive walker, not only its path predicate: excluded
    // scratch files must not become ZIP entries while required source remains.
    const filterRoot = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'harness-backup-filter-'));
    try {
      fs.mkdirSync(path.join(filterRoot, 'tests', 'regression', 'goldens'), { recursive: true });
      fs.mkdirSync(path.join(filterRoot, 'tools', 'cache'), { recursive: true });
      fs.mkdirSync(path.join(filterRoot, 'nested', '.cache'), { recursive: true });
      fs.mkdirSync(path.join(filterRoot, 'tools', 'bin', 'lavapipe'), { recursive: true });
      fs.mkdirSync(path.join(filterRoot, 'tools', 'bin', 'win32-x64'), { recursive: true });
      fs.mkdirSync(path.join(filterRoot, 'reports', 'latest'), { recursive: true });
      fs.mkdirSync(path.join(filterRoot, 'reports', 'baselines'), { recursive: true });
      fs.writeFileSync(path.join(filterRoot, 'src.ts'), 'source');
      fs.writeFileSync(path.join(filterRoot, 'comp.spv'), 'temporary');
      fs.writeFileSync(path.join(filterRoot, 'scratch.tmp'), 'temporary');
      fs.writeFileSync(path.join(filterRoot, 'nested', '.cache', 'index.bin'), 'temporary');
      fs.writeFileSync(path.join(filterRoot, 'tools', 'cache', 'frag.spv'), 'temporary');
      fs.writeFileSync(path.join(filterRoot, 'tools', 'bin', 'lavapipe', 'libvulkan_lvp.so'), 'optional');
      fs.writeFileSync(path.join(filterRoot, 'tools', 'bin', 'win32-x64', 'reshade-fxc.exe'), 'required');
      fs.writeFileSync(path.join(filterRoot, 'tools', 'bin', 'win32-x64', 'vkexec.exe'), 'optional');
      fs.writeFileSync(path.join(filterRoot, 'reports', 'latest', 'EchelonFX.json'), 'generated');
      fs.writeFileSync(path.join(filterRoot, 'reports', 'baselines', 'EchelonFX.json'), 'baseline');
      fs.writeFileSync(path.join(filterRoot, 'tests', 'regression', 'goldens', 'EchelonFX.json'), '{}');
      fs.writeFileSync(path.join(filterRoot, 'tests', 'regression', 'goldens', 'EchelonFX.json.bak'), '{}');
      const compact = harnessBackupEntries(filterRoot);
      const compactPaths = new Set(compact.map((entry) => entry.path.replace(/^qa\/integrations\/reshade\//, '')));
      assert(compactPaths.has('src.ts') && compactPaths.has('tools/bin/win32-x64/reshade-fxc.exe'), 'compact backup retains harness source and platform compiler');
      assert(compactPaths.has('reports/baselines/EchelonFX.json') && compactPaths.has('tests/regression/goldens/EchelonFX.json'), 'compact backup retains active regression/performance baselines');
      assert(!compactPaths.has('reports/latest/EchelonFX.json') && !compactPaths.has('tools/bin/lavapipe/libvulkan_lvp.so') && !compactPaths.has('tools/bin/win32-x64/vkexec.exe'), 'compact backup omits generated reports and optional GPU binaries');
      assert(!compactPaths.has('scratch.tmp') && !compactPaths.has('nested/.cache/index.bin'), 'compact backup omits scratch files and nested caches');
      const gpu = harnessBackupEntries(filterRoot, { includeGpuRuntime: true });
      const gpuPaths = new Set(gpu.map((entry) => entry.path.replace(/^qa\/integrations\/reshade\//, '')));
      assert(gpuPaths.has('tools/bin/lavapipe/libvulkan_lvp.so') && gpuPaths.has('tools/bin/win32-x64/vkexec.exe'), '--with-gpu archive profile restores optional GPU binaries');
      assert(!gpuPaths.has('reports/latest/EchelonFX.json'), '--with-gpu never reintroduces temporary reports');
      const entries = harnessBackupEntries(filterRoot);
      const paths = new Set(entries.map((entry) => entry.path));
      assert(paths.has('qa/integrations/reshade/src.ts') && paths.has('qa/integrations/reshade/tests/regression/goldens/EchelonFX.json'), 'backup walker retains source and active golden');
      assert(![...paths].some((entry) => entry.endsWith('.spv') || entry.endsWith('.json.bak')), 'backup walker omits loose SPIR-V and inactive golden backups');
      const efxRoot = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'harness-efx-backup-filter-'));
      try {
        const efxFiles = [
          path.join(efxRoot, 'EchelonFX', 'Core', 'EchelonFX_Framework.fx'),
          path.join(efxRoot, 'EchelonFX', 'Catalogs', 'EchelonFX_DirtCatalog.fxh'),
          path.join(efxRoot, 'EchelonFX', 'tmp', 'old.fx'),
          path.join(efxRoot, 'EchelonFX', '.cache', 'catalog.bin'),
          path.join(efxRoot, 'EchelonFX', 'Core', 'notes.log'),
          path.join(efxRoot, 'OtherGroup', 'tmp', 'keep.fx'),
        ];
        const selected = new Set(filterEchelonFxFiles(efxFiles, efxRoot));
        assert(selected.has(efxFiles[0]) && selected.has(efxFiles[1]) && selected.has(efxFiles[5]), 'EchelonFX archive filter preserves active code/catalogs and leaves other groups untouched');
        assert(!selected.has(efxFiles[2]) && !selected.has(efxFiles[3]) && !selected.has(efxFiles[4]), 'EchelonFX archive filter removes temp, cache and log content');
      } finally {
        fs.rmSync(efxRoot, { recursive: true, force: true });
      }
    } finally {
      fs.rmSync(filterRoot, { recursive: true, force: true });
    }
  });

  // ----------------------------------------------------- generatedPermutations
  await run('EchelonFX loose texture backups', async () => {
    const root = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'harness-loose-efx-'));
    try {
      const shaders = path.join(root, 'Shaders');
      const textures = path.join(root, 'Textures');
      const groupShaderRoot = path.join(shaders, 'EchelonFX');
      const tools = path.join(groupShaderRoot, 'Tools');
      const dirt = path.join(textures, 'EchelonFX', 'LensDirt');
      const luts = path.join(textures, 'EchelonFX', 'LUTs');
      fs.mkdirSync(tools, { recursive: true });
      fs.mkdirSync(dirt, { recursive: true });
      fs.mkdirSync(luts, { recursive: true });
      fs.mkdirSync(path.join(root, 'qa', 'integrations', 'reshade'), { recursive: true });
      fs.writeFileSync(path.join(groupShaderRoot, 'Group.fx'), 'technique EchelonFX {}');
      fs.writeFileSync(path.join(tools, 'efx_catalog.exe'), Buffer.from('catalog tool fixture'));
      fs.writeFileSync(path.join(tools, 'efx_texresize.exe'), Buffer.from('resizer tool fixture'));

      const texturePayloads = new Map<string, Buffer>([
        ['Textures/EchelonFX/EFX_BlueNoise64.png', Buffer.from([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4])],
        ['Textures/EchelonFX/LensDirt/Original.png', Buffer.from('original dirt texture bytes')],
        ['Textures/EchelonFX/LUTs/Film.cube', Buffer.from('LUT_3D_SIZE 2\n0 0 0\n')],
        ['Textures/EchelonFX/LUTs/Film.png', Buffer.from('lossless LUT panel bytes')],
      ]);
      for (const [archivePath, data] of texturePayloads) {
        const target = path.join(root, archivePath);
        fs.mkdirSync(path.dirname(target), { recursive: true });
        fs.writeFileSync(target, data);
      }

      const cfgLoose = structuredClone(cfg) as ResolvedConfig;
      cfgLoose.codebaseRoot = root;
      cfgLoose.shadersRoot = shaders;
      cfgLoose.texturesRoot = textures;
      cfgLoose.sandboxDir = path.join(root, 'qa', 'integrations', 'reshade', 'sandbox');
      cfgLoose.reportsDir = path.join(root, 'qa', 'integrations', 'reshade', 'reports');
      cfgLoose.artifactsDir = path.join(root, 'qa', 'integrations', 'reshade', 'artifacts');
      cfgLoose.fixturesDir = path.join(root, 'qa', 'integrations', 'reshade', 'fixtures');
      cfgLoose.config = { ...cfgLoose.config, backup: {} };

      const backup = await createBackup(cfgLoose, { now: new Date(2025, 0, 2, 4, 0, 0) });
      assert(backup.counts.textures === texturePayloads.size, `full backup counts every loose EchelonFX texture (${backup.counts.textures})`);
      const archived = new Set(zipRead(fs.readFileSync(backup.zipPath)).map((entry) => entry.path));
      assert([...texturePayloads.keys()].every((name) => archived.has(name)), 'full ZIP contains all canonical EchelonFX texture paths');
      assert(![...archived].some((name) => name.endsWith('EchelonFXTextures.pak')), 'full ZIP does not contain an asset package');
      assert(archived.has('Shaders/EchelonFX/Tools/efx_catalog.exe'), 'catalog tool remains in the shader tree');
      assert(archived.has('Shaders/EchelonFX/Tools/efx_texresize.exe'), 'texture resizer remains in the shader tree');

      const groupBackup = await createGroupBackup(cfgLoose, {
        name: 'EchelonFX', dir: groupShaderRoot, effectFiles: [], presetFiles: [],
      }, { now: new Date(2025, 0, 2, 4, 0, 1) });
      assert(groupBackup.counts.textures === texturePayloads.size, 'EchelonFX group backup includes every loose texture');
      const groupArchived = new Set(zipRead(fs.readFileSync(groupBackup.zipPath)).map((entry) => entry.path));
      assert([...texturePayloads.keys()].every((name) => groupArchived.has(name)), 'EchelonFX group ZIP contains all texture paths');
      assert(![...groupArchived].some((name) => name.endsWith('EchelonFXTextures.pak')), 'EchelonFX group ZIP does not contain an asset package');

      fs.rmSync(shaders, { recursive: true, force: true });
      fs.rmSync(textures, { recursive: true, force: true });
      const groupRestored = await restoreLatestGroupBackup(cfgLoose, 'EchelonFX');
      for (const [archivePath, data] of texturePayloads) {
        assert(fs.readFileSync(path.join(root, archivePath)).equals(data), `group restore recreates ${archivePath}`);
      }
      assert(groupRestored.filesRestored >= texturePayloads.size, 'group restore counts loose shader and texture entries');

      fs.rmSync(shaders, { recursive: true, force: true });
      fs.rmSync(textures, { recursive: true, force: true });
      const restored = await restoreLatestBackup(cfgLoose);
      for (const [archivePath, data] of texturePayloads) {
        assert(fs.readFileSync(path.join(root, archivePath)).equals(data), `full restore recreates ${archivePath}`);
      }
      assert(restored.filesRestored === backup.entries, 'full restore count matches ZIP entry count');
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  });

  await run('generatedPermutations', () => {
    const levels = [
      { value: 0, label: 'Performance' },
      { value: 1, label: 'Balanced' },
      { value: 2, label: 'Quality' },
      { value: 3, label: 'Ultra' },
    ];
    const plan = buildQualityImplementationPlan(
      levels,
      [
        { name: 'FX_A_Implementation', items: ['Fast', 'Accurate'] },
        { name: 'FX_B_Implementation', items: ['Scalar', 'Vector', 'Hybrid'] },
      ],
      { name: 'FX_Quality', items: ['Performance', 'Balanced', 'Quality', 'Ultra', 'Global'] },
    );
    assert(plan.length === 20, `quality x every selector-item pair (got ${plan.length})`);
    assert(plan.every((item) => item.implementationChoices.length === 1), 'each generated case varies one Implementation selector while holding other selectors at defaults');
    assert(plan.every((item) => item.qualityOverride?.index === 4 && item.qualityOverride.label === 'Global'), 'each case forces local Quality to Global');
    assert(new Set(plan.map((item) => item.qualityValue)).size === 4, 'all concrete compile-time quality values represented');
    assert(plan.filter((item) => item.qualityValue === 0).length === 5, 'each quality tier covers every Implementation selector item');
    const noImplementation = buildQualityImplementationPlan(levels, []);
    assert(noImplementation.length === 4 && noImplementation.every((item) => item.implementationChoices.length === 0), 'effects without Implementation selectors still compile at every quality tier');
    const withoutGlobal = buildQualityImplementationPlan(levels, [], { name: 'FX_Quality', items: ['Performance', 'Balanced'] });
    assert(withoutGlobal.every((item) => item.qualityOverride === null), 'no synthetic Global override when selector has no Global item');

    const d3d11 = {
      targetName: 'd3d11-sm50', required: true, attempted: true, selectors: 3,
      total: 10, passed: 10, failures: [], compileMs: 120,
      selectorCases: 4, qualityDefineCases: 6, qualityLevels: 4,
    };
    const d3d9 = {
      targetName: 'd3d9-sm30', required: false, attempted: true, selectors: 3,
      total: 10, passed: 9, failures: ['Effect.fx: selector case failed'],
      compileMs: 95, selectorCases: 4, qualityDefineCases: 6, qualityLevels: 4,
    };
    const matrix = aggregateSelectorPermutationResults([d3d11, d3d9]);
    assert(matrix.targets.join(',') === 'd3d11-sm50,d3d9-sm30', 'permutation matrix preserves target order');
    assert(matrix.total === 20 && matrix.passed === 19, 'permutation matrix sums every target compile');
    assert(matrix.requiredTotal === 10 && matrix.requiredPassed === 10, 'required-target cases define the normal permutation gate');
    assert(matrix.selectorCases === 4 && matrix.qualityDefineCases === 6, 'permutation report records unique per-target case counts');
    assert(matrix.failures.length === 0 && matrix.informationalFailures.length === 1
      && matrix.informationalFailures[0].startsWith('d3d9-sm30:'), 'informational failures remain visible without becoming required failures');
    assert(matrix.compileMs === 215 && matrix.targetResults.length === 2, 'permutation matrix retains target timing and details');

    const permutationGate = (strict: boolean, result = matrix) => evaluateGates({
      requiredTargetsFailed: [],
      informationalTargetsFailed: [],
      newWarnings: 0,
      missingIncludes: [],
      missingTextures: [],
      criticalFindings: 0,
      portabilityFindingsForRequired: 0,
      semanticCriticalFindings: 0,
      uncoveredHeaders: [],
      goldenMatch: 'match',
      perfVerdict: 'pass',
      selectorPermutations: result,
      stressAttempted: true,
      stressFailures: [],
      visual: { attempted: false, ok: false },
      reportWritten: true,
      strict,
    }).find((gate) => gate.gate === 'permutation.selectors');

    assert(permutationGate(false)?.status === 'pass',
      'optional permutation failure does not gate without --strict');
    assert(permutationGate(true)?.status === 'fail',
      'optional permutation failure is escalated by --strict');

    const requiredFailure = aggregateSelectorPermutationResults([
      { ...d3d11, passed: 9, failures: ['required compile failure'] },
      { ...d3d9, passed: 10, failures: [] },
    ]);
    assert(permutationGate(false, requiredFailure)?.status === 'fail',
      'required-target permutation failure gates even without --strict');
    let mismatchRejected = false;
    try {
      aggregateSelectorPermutationResults([d3d11, { ...d3d9, total: 11 }]);
    } catch {
      mismatchRejected = true;
    }
    assert(mismatchRejected, 'permutation aggregation rejects inconsistent target case plans');
  });

  // --------------------------------------------------------- 16. crossEffect
  await run('crossEffect', () => {
    // Synthetic compiler dumps (the --dump-textures TSV contract).
    const dumpA = [
      'TEX\tV__depthTex\tdepthTex\tDEPTH\t1\t1\t1\t1\t0\t0\t',
      'TEX\tV__scratch\tscratch\t\t800\t600\t1\t1\t28\t0\t',
      'TEX\tV__shared\tshared\t\t800\t600\t1\t1\t28\t0\t',
      'TEX\tV__pooled\tpooled\t\t800\t600\t1\t1\t28\t1\t',
      'TEX\tV__imgA\timgA\t\t64\t64\t1\t1\t28\t0\tnoise.png',
    ].join('\n');
    const dumpB = [
      'TEX\tV__depthTex\tdepthTex\t\t800\t600\t1\t1\t54\t1\t',   // semantic conflict (SMAA case)
      'TEX\tV__scratch\tscratch\t\t400\t300\t1\t1\t28\t0\t',   // description conflict (SSVS case)
      'TEX\tV__shared\tshared\t\t800\t600\t1\t1\t28\t0\t',   // identical scratch -> info
      'TEX\tV__pooled\tpooled\t\t800\t600\t1\t1\t28\t1\t',   // pooled + identical -> OK
      'TEX\tV__imgA\timgA\t\t64\t64\t1\t1\t28\t0\tother.png', // source conflict
    ].join('\n');
    const a = parseTextureDump(dumpA, 'PackA/A.fx', 'texture depthTex : DEPTH;\ntexture scratch { Width = 800; Height = 600; };');
    const b = parseTextureDump(dumpB, 'PackB/B.fx');
    assert(a.length === 5 && b.length === 5, 'dump parsing yields 5 textures each', `${a.length}/${b.length}`);
    assert(a[0].semantic === 'DEPTH' && a[1].semantic === '', 'semantic fields parsed');
    assert(a[1].width === 800 && b[1].width === 400, 'resolved dimensions parsed');
    assert(a[4].source === 'noise.png' && b[4].source === 'other.png', 'source annotations parsed');
    assert(a[3].pooled && b[3].pooled, 'pooled flag parsed');
    assert(a[0].srcLine === 1, 'best-effort source line lookup', String(a[0].srcLine));
    assert(b[0].srcLine === 0, 'no raw source -> line 0', String(b[0].srcLine));

    const result = checkTextureCollisions([...a, ...b]);
    const rules = result.findings.map((f) => f.rule);
    assert(rules.includes('SEM-TEX-NAME-SEMANTIC-CONFLICT'), 'semantic conflict detected (SMAA/FakeRaytracingFull case)');
    assert(rules.includes('SEM-TEX-NAME-DESCRIPTION-CONFLICT'), 'description conflict detected (SSVS/Lamps case)');
    assert(rules.includes('SEM-TEX-NAME-SOURCE-CONFLICT'), 'source image conflict detected');
    assert(rules.includes('SEM-TEX-NAME-SHARED-SCRATCH'), 'identical non-pooled scratch reported as info');
    assert(!result.findings.some((f) => f.severity === 'error' && f.message.includes("'pooled'")), 'pooled + identical description: no finding');
    assert(result.textureNames === 5 && result.effects === 2, 'registry counts', `${result.textureNames}/${result.effects}`);

    // Namespace isolation: V__NS__depthTex never collides with V__depthTex.
    const ns = parseTextureDump('TEX\tV__DH__NS__depthTex\tdepthTex\t\t800\t600\t1\t1\t54\t0\t', 'DH/dh.fx');
    const isolated = checkTextureCollisions([...a.slice(0, 1), ...ns]);
    assert(isolated.findings.length === 0, 'namespaced texture does not collide with same bare name');
    // Semantic textures that agree merge by design.
    const sameSem = parseTextureDump('TEX\tV__depthTex\tdepthTex\tDEPTH\t1\t1\t1\t1\t0\t0\t', 'PackC/C.fx');
    const ok = checkTextureCollisions([...a.slice(0, 1), ...sameSem]);
    assert(ok.findings.length === 0, 'same-semantic declarations merge without findings');
    // Grouped output: one finding per name even with many declarers.
    const many: TextureDecl[] = [];
    for (let i = 0; i < 9; i++) many.push({ ...a[2], effect: `PackX/E${i}.fx` });
    const grouped = checkTextureCollisions(many);
    assert(grouped.findings.length === 1, 'shared-scratch findings are grouped per name', String(grouped.findings.length));
  });

  // ------------------------------------------------------------ 17. newRules
  await run('newRules', () => {
    // PORT-UNROLL-SAMPLE-LOOP: [unroll] + sampling loop fires (SimpleSSR case),
    // [loop] and pure-ALU unrolled loops stay silent.
    const unrollUnit = `#line 1 "unroll.fx"
texture2D tA { Width = 800; Height = 600; Format = RGBA8; };
sampler2D smp { Texture = tA; };
float4 PSHaz(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
        float4 acc = 0;
        [unroll]
        for (int i = 0; i < 32; i++)
        {
                acc += tex2D(smp, uv + i * 0.001);
                if (acc.r > 1.0) break;
        }
        return acc;
}
float4 PSOk(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
        float4 acc = 0;
        [loop]
        for (int i = 0; i < 32; i++)
        {
                acc += tex2D(smp, uv + i * 0.001);
                if (acc.r > 1.0) break;
        }
        return acc;
}
float4 PSMath(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
        float acc = 0;
        [unroll]
        for (int i = 0; i < 8; i++)
        {
                acc += sin(i * 0.1);
        }
        return acc;
}
`;
    const findings = analyzeUnit({ unitName: 'unroll.fx', preprocessed: unrollUnit, scenario: {} as never, scenarioName: 'test' });
    const unrollHits = findings.filter((f) => f.rule === 'PORT-UNROLL-SAMPLE-LOOP');
    assert(unrollHits.length === 1, 'exactly one unroll-sample-loop finding (hazard form only)', String(unrollHits.length));
    assert(unrollHits[0].file === 'unroll.fx', 'finding maps to original file via #line');

    // SEM-DEAD-MIP-READ: literal mip > 0 on a never-generated chain fires;
    // GenerateMipmaps pass, source image, storage access and mip 0 stay silent.
    const mipUnit = `#line 1 "mip.fx"
texture2D deadChain { Width = 800; Height = 600; Format = RGBA16F; MipLevels = 8; };
texture2D genChain { Width = 800; Height = 600; Format = RGBA16F; MipLevels = 8; };
texture2D imgChain < source = "noise.png"; > { Width = 64; Height = 64; Format = RGBA8; MipLevels = 4; };
texture2D stChain { Width = 800; Height = 600; Format = RGBA16F; MipLevels = 8; };
sampler2D sDead { Texture = deadChain; };
sampler2D sGen { Texture = genChain; };
sampler2D sImg { Texture = imgChain; };
storage2D stAcc { Texture = stChain; };
sampler2D sSt { Texture = stChain; };
float4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
        float4 a = tex2Dlod(sDead, float4(uv, 0, 2));
        float4 b = tex2Dlod(sGen, float4(uv, 0, 2));
        float4 c = tex2Dlod(sImg, float4(uv, 0, 2));
        float4 d = tex2Dlod(sDead, float4(uv, 0, 0));
        float4 e = tex2Dfetch(sSt, int2(1, 1), 3);
        float4 f = tex2Dlod(sDead, float4(uv, 0, MipUniform));
        return a + b + c + d + e + f;
}
technique T
{
        pass { VertexShader = PostProcessVS; PixelShader = PS; RenderTarget = genChain; GenerateMipmaps = true; }
}
`;
    const mipModule = parseModule(mipUnit, 'mip.fx');
    const mipFindings = analyzeSemantics({
      modules: new Map([['mip.fx', mipModule]]),
      texts: new Map([['mip.fx', mipUnit]]),
      textureResolver: () => null,
      rel: (f) => f,
    });
    const mipHits = mipFindings.filter((f) => f.rule === 'SEM-DEAD-MIP-READ');
    assert(mipHits.length === 1, 'exactly one dead-mip finding (ungenerated chain, literal level > 0)', String(mipHits.length));
    assert(mipHits[0].message.includes('sDead') && mipHits[0].message.includes('level 2'), 'finding names sampler and level');

    // The capital-M spelling "GenerateMipMaps" is an exact alias accepted by
    // the vendored compiler (effect_parser_stmt.cpp), so a chain generated
    // through it must also silence the dead-mip rule (regression: only the
    // lower-case-M form was honored, producing false positives on upstream
    // effects like Barbatos BaBa_Launcher).
    const mipAliasUnit = `#line 1 "mipalias.fx"
texture2D genAliasChain { Width = 800; Height = 600; Format = RGBA16F; MipLevels = 8; };
sampler2D sAlias { Texture = genAliasChain; };
float4 PSAlias(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
        return tex2Dlod(sAlias, float4(uv, 0, 2));
}
technique TAlias
{
        pass { VertexShader = PostProcessVS; PixelShader = PSAlias; RenderTarget = genAliasChain; GenerateMipMaps = true; }
}
`;
    const aliasFindings = analyzeSemantics({
      modules: new Map([['mipalias.fx', parseModule(mipAliasUnit, 'mipalias.fx')]]),
      texts: new Map([['mipalias.fx', mipAliasUnit]]),
      textureResolver: () => null,
      rel: (f) => f,
    }).filter((f) => f.rule === 'SEM-DEAD-MIP-READ');
    assert(aliasFindings.length === 0, 'GenerateMipMaps alias generates the chain (no dead-mip finding)', String(aliasFindings.length));

    // Sampler-state vocabulary must mirror the vendored compiler exactly
    // (effect_parser_stmt.cpp sampler branch, incl. alias pairs): every state
    // the compiler accepts must not be flagged as unknown, and genuinely
    // unknown states must still be flagged.
    const smpUnit = `texture2D tS { Width = 8; Height = 8; Format = RGBA8; };
sampler2D sAll {
        Texture = tS; AddressU = CLAMP; AddressV = CLAMP; AddressW = CLAMP;
        MinFilter = LINEAR; MagFilter = LINEAR; MipFilter = LINEAR;
        MinLOD = 0.0f; MaxLOD = 1000.0f; MipLODBias = 0.0f; SRGBTexture = false;
};
sampler2D sAlias { Texture = tS; MaxMipLevel = 1.0f; MipMapLodBias = 0.5f; SRGBReadEnable = true; };
sampler2D sBad { Texture = tS; NotARealState = 1; };
float4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return tex2D(sAll, uv) + tex2D(sAlias, uv) + tex2D(sBad, uv); }
technique T { pass { VertexShader = PostProcessVS; PixelShader = PS; } }
`;
    const smpFindings = analyzeSemantics({
      modules: new Map([['smp.fx', parseModule(smpUnit, 'smp.fx')]]),
      texts: new Map([['smp.fx', smpUnit]]),
      textureResolver: () => null,
      rel: (f) => f,
    });
    const unknownHits = smpFindings.filter((f) => f.rule === 'SEM-UNKNOWN-SAMPLER-STATE');
    assert(unknownHits.length === 1, 'exactly one unknown sampler state finding', String(unknownHits.length));
    assert(unknownHits[0].message.includes('NotARealState'), 'finding names the unknown state');

    // Texture-size mismatch semantics: ReShade CREATES the texture with the
    // declared dimensions and RESIZES the source image to them at load
    // (runtime.cpp update_texture -> stbir_resize). A mismatch is a resize
    // directive (often intentional, e.g. mask stretched to screen), so it
    // must be info severity, never a warning, and the message must not claim
    // "ReShade uses the image dimensions".
    const texUnit = `texture2D maskTex < source = "mask.png"; > { Width = 1920; Height = 1080; Format = RGBA8; };
sampler2D sMask { Texture = maskTex; };
float4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return tex2D(sMask, uv); }
technique T { pass { VertexShader = PostProcessVS; PixelShader = PS; } }
`;
    const texFindings = analyzeSemantics({
      modules: new Map([['tex.fx', parseModule(texUnit, 'tex.fx')]]),
      texts: new Map([['tex.fx', texUnit]]),
      textureResolver: (s: string) => `/images/${s}`,
      imageDims: () => [960, 540],
      rel: (f) => f,
    });
    const mismatches = texFindings.filter((f) => f.rule === 'SEM-TEXTURE-SIZE-MISMATCH');
    assert(mismatches.length === 1, 'texture-size mismatch reported', String(mismatches.length));
    assert(mismatches[0].severity === 'info', 'texture-size mismatch is info (resize directive, not defect)', mismatches[0].severity);
    assert(!mismatches[0].message.includes('uses the image dimensions'), 'message no longer claims wrong runtime semantics');
    // Ground truth against the real vendored compiler: every alias state compiles.
    if (isFile(cfg.fxcPath)) {
      const tmpSmp = fs.mkdtempSync(path.join(os.tmpdir(), 'harness-smpstates-'));
      try {
        fs.writeFileSync(path.join(tmpSmp, 'ReShade.fxh'), 'void PostProcessVS(uint id : SV_VertexID, out float4 p : SV_Position, out float2 t : TEXCOORD) { t = float2((id << 1) & 2, id & 2); p = float4(t * 2.0 - 1.0, 0.0, 1.0); }\n');
        const eff = path.join(tmpSmp, 'smp.fx');
        fs.writeFileSync(eff, '#include "ReShade.fxh"\n' + smpUnit.replace('sampler2D sBad { Texture = tS; NotARealState = 1; }', 'sampler2D sBad { Texture = tS; }'));
        const res = spawnSync(cfg.fxcPath, ['--validate', '--hlsl', '--shader-model', '50', '-I', tmpSmp, eff], { encoding: 'utf8' });
        assert(res.status === 0, 'vendored compiler accepts MinLOD/MaxLOD/MaxMipLevel/MipMapLodBias/SRGBReadEnable', res.stderr);
      } finally {
        fs.rmSync(tmpSmp, { recursive: true, force: true });
      }
    }
  });

  // ------------------------------------------------------ 17b. fxcCompat
  // D3D-compiler parity rules: X3571 pow-domain dataflow + X3511/compile-OOM
  // unroll cascades (the MotionFocus.fx wild case).
  await run('fxcCompat', () => {
    const fx = (body: string, uniforms = ''): string => `#line 1 "fxcc.fx"
${uniforms}
float4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
${body}
}
technique T { pass { VertexShader = PostProcessVS; PixelShader = PS; } }
`;
    const runFx = (body: string, uniforms = '') => analyzeUnit({ unitName: 'fxcc.fx', preprocessed: fx(body, uniforms), scenario: {} as never, scenarioName: 'test' });

    // 1. Proven negative-capable base -> DOMAIN error: a - b with both
    // saturate'd spans [-1, 1] under a dynamic exponent.
    {
      const findings = runFx(`  float a = saturate(uv.x);
      float b = saturate(uv.y);
      float r = pow(a - b, 2.2);
      return float4(r, 0, 0, 1);`);
      const dom = findings.filter((f) => f.rule === 'FXC-POW-NEGATIVE-DOMAIN');
      assert(dom.length === 1, 'pow(saturate - saturate, 2.2) fires DOMAIN error', JSON.stringify(findings.map((f) => f.rule)));
      assert(dom[0].severity === 'error', 'DOMAIN is error severity', dom[0].severity);
    }
    // 2. Proven-safe shapes stay silent: saturate base, max(base, 0), abs base,
    // uniform with ui_min >= 0, and literal-integer exponents (multiply path).
    {
      const uniforms = `uniform float UI0 < ui_min = 0.0; ui_max = 1.0; > = 0.5;
uniform float RAW;`;
      const findings = runFx(`  float x = saturate(uv.x);
      float r = pow(x, 2.2) + pow(max(x, 0.0), 1.5) + pow(abs(x - 0.5), 2.0)
              + pow(UI0, RAW) + pow(RAW, 2.2);
      return float4(r, 0, 0, 1);`, uniforms);
      const powHits = findings.filter((f) => f.rule === 'FXC-POW-NEGATIVE-DOMAIN' || f.rule === 'FXC-POW-NEGATIVE-RISK');
      assert(powHits.length === 1, 'only pow(RAW, 2.2)-style unproven base warns', JSON.stringify(powHits.map((f) => `${f.rule}:${f.snippet.slice(0, 40)}`)));
      assert(powHits[0].rule === 'FXC-POW-NEGATIVE-RISK', 'unproven base is the RISK warning', powHits[0].rule);
      assert(powHits[0].severity === 'warning', 'RISK is warning severity', powHits[0].severity);
    }
    // 3. Square rule: d * d energy forms prove non-negative through an
    // unprovable operand.
    {
      const findings = runFx(`  float d = tex2D(Smp, uv).r * 2.0 - 1.0;
      float v = d * d;
      float r = pow(v, 0.5);
      return float4(r, 0, 0, 1);`);
      const powHits = findings.filter((f) => f.rule === 'FXC-POW-NEGATIVE-DOMAIN' || f.rule === 'FXC-POW-NEGATIVE-RISK');
      assert(powHits.length === 0, 'pow(d*d, e) is proven non-negative (square rule)', JSON.stringify(powHits.map((f) => f.rule)));
    }
    // 4. Interprocedural proof: a helper whose every return is saturate-shaped
    // feeds pow without a warning.
    {
      const helperUnit = `#line 1 "fxcc.fx"
float Helper(float x) { return saturate(x * 2.0); }
float4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
      float r = pow(Helper(uv.x), 1.7);
      return float4(r, 0, 0, 1);
}
technique T { pass { VertexShader = PostProcessVS; PixelShader = PS; } }
`;
      const findings = analyzeUnit({ unitName: 'fxcc.fx', preprocessed: helperUnit, scenario: {} as never, scenarioName: 'test' });
      const powHits = findings.filter((f) => f.rule === 'FXC-POW-NEGATIVE-DOMAIN' || f.rule === 'FXC-POW-NEGATIVE-RISK');
      assert(powHits.length === 0, 'pow(saturate-shaped helper, e) proven via return envelope', JSON.stringify(powHits.map((f) => f.rule)));
    }
    // 5. Unroll cascade: the MotionFocus shape (unattributed outer x [unroll]
    // inner, tex2Dlod body, macro-arithmetic trip counts) fires the FAILURE
    // error; marking the outer loop [loop] silences it.
    {
      const cascadeBody = `  float3 acc = 0;
      float2 coord = float2(0, 0);
      for (float i = 2.0f; i < 800/2; i=i+800/192f)
      {
        coord.x = 1.0/800*i*2;
        [unroll]
        for (float j = 2.0f; j < 600/2; j=j+600/108f)
        {
          coord.y = 1.0/600*j*2;
          acc += tex2Dlod(Smp, float4(coord, 0.0, 0.0)).rgb;
        }
      }
      return float4(acc, 1);`;
      const uniforms = 'texture2D T1 { Width = 800; Height = 600; Format = RGBA8; };\nsampler2D Smp { Texture = T1; };';
      const findings = runFx(cascadeBody, uniforms);
      const fail = findings.filter((f) => f.rule === 'FXC-UNROLL-CASCADE-FAILURE');
      assert(fail.length === 1, 'MotionFocus-shaped cascade fires FAILURE error', JSON.stringify(findings.map((f) => `${f.rule}:${f.line}`)));
      assert(fail[0].message.includes('5184'), 'estimated expansion reported (96x54)', fail[0].message.slice(0, 120));
      assert((fail[0].target ?? '').includes('d3d11-sm50'), 'cascade targets the HLSL matrix', fail[0].target);
      const loopBody = cascadeBody.replace('for (float i = 2.0f;', '[loop]\n      for (float i = 2.0f;');
      const findings2 = runFx(loopBody, uniforms);
      const fail2 = findings2.filter((f) => f.rule === 'FXC-UNROLL-CASCADE-FAILURE' || f.rule === 'FXC-UNROLL-CASCADE-RISK');
      assert(fail2.length === 0, '[loop] on the outer loop silences the cascade', JSON.stringify(findings2.map((f) => f.rule)));
    }
    // 6. Gradient flattening: implicit-LOD samples inside a [unroll] loop with
    // a per-iteration fetch weight above the advisory budget.
    {
      const uniforms = 'texture2D T1 { Width = 800; Height = 600; Format = RGBA8; };\nsampler2D Smp { Texture = T1; };';
      const body = `  float3 acc = 0;
      [unroll] for (int k = 0; k < 20; ++k)
      {
        acc += tex2D(Smp, uv + float2(k * 0.01, 0)).rgb;
        acc += tex2D(Smp, uv - float2(k * 0.01, 0)).rgb;
        acc += tex2D(Smp, uv + float2(0, k * 0.01)).rgb;
        acc += tex2D(Smp, uv - float2(0, k * 0.01)).rgb;
        acc += tex2D(Smp, uv + float2(k * 0.01, k * 0.01)).rgb;
        acc += tex2D(Smp, uv - float2(k * 0.01, k * 0.01)).rgb;
        acc += tex2D(Smp, uv + float2(k * 0.01, -k * 0.01)).rgb;
        acc += tex2D(Smp, uv - float2(k * 0.01, -k * 0.01)).rgb;
      }
      return float4(acc, 1);`;
      const findings = runFx(body, uniforms);
      const hits = findings.filter((f) => f.rule === 'FXC-UNROLL-CASCADE-RISK' || f.rule === 'FXC-UNROLL-CASCADE-FAILURE');
      assert(hits.length >= 1, 'gradient-forced sampling unroll is flagged', JSON.stringify(findings.map((f) => f.rule)));
    }
    // 7. Small idiomatic tap loops stay silent (no cascade findings).
    {
      const uniforms = 'texture2D T1 { Width = 800; Height = 600; Format = RGBA8; };\nsampler2D Smp { Texture = T1; };';
      const body = `  float3 acc = 0;
      [unroll] for (int k = 0; k < 8; ++k)
        acc += tex2D(Smp, uv + k * 0.01).rgb;
      return float4(acc, 1);`;
      const findings = runFx(body, uniforms);
      const hits = findings.filter((f) => f.rule === 'FXC-UNROLL-CASCADE-RISK' || f.rule === 'FXC-UNROLL-CASCADE-FAILURE');
      assert(hits.length === 0, '8-tap idiomatic loop below every budget', JSON.stringify(findings.map((f) => f.rule)));
    }
    // Guard against FXC loop expansion: both variable-work polygon loops stay
    // rolled, and the tap loop uses a fixed ceiling plus its runtime tap bound.
    {
      const dofPath = path.join(cfg.shadersRoot, 'EchelonFX', 'Cinematic', 'EchelonFX_DepthOfField.fx');
      assert(isFile(dofPath), 'Depth of Field shader is present for the X3511 regression guard');
      if (isFile(dofPath)) {
        const source = fs.readFileSync(dofPath, 'utf8');
        const polygonStart = source.indexOf('void EFX_DOF_PolygonLadder(');
        const polygonEnd = polygonStart >= 0 ? source.indexOf('\n}', polygonStart) : -1;
        const polygon = polygonStart >= 0 && polygonEnd > polygonStart ? source.slice(polygonStart, polygonEnd) : '';
        assert(/\[loop\]\s*for\s*\(int ring = 0; ring < 4; \+\+ring\)/.test(polygon),
          'DoF polygon ring loop remains rolled to avoid X3511 expansion');
        assert(/\[loop\]\s*for\s*\(int tap = 0; tap < 16; \+\+tap\)/.test(polygon) &&
          /if\s*\(tap < tapCount\)/.test(polygon),
          'DoF polygon tap loop remains bounded and rolled to avoid X3511 expansion');
      }
    }
  });

  // ------------------------------------------------------- 18. compilerDiag
  await run('compilerDiag', () => {
    // The ReShade runtime D3D compiler reports a column range for this X3511
    // failure. Keep the exact log shape under test so the parser cannot silently
    // drop the diagnostic and leave only an unstructured process exit code.
    const x3511 = parseDiagnostics(
      String.raw`A:\Games\Batman - Arkham Knight\Binaries\Win64\Shader@0x000000018FB29180(1582,11-26): error X3511: unable to unroll loop, loop does not appear to terminate in a timely manner (4 iterations) or unrolled loop is too large`,
    );
    assert(x3511.length === 1, 'runtime X3511 diagnostic with a column range is parsed', JSON.stringify(x3511));
    assert(x3511[0]?.severity === 'error' && x3511[0]?.code === 'X3511',
      'runtime X3511 remains a structured compile error', JSON.stringify(x3511[0]));
    assert(x3511[0]?.line === 1582 && x3511[0]?.column === 11,
      'runtime X3511 retains source location start', JSON.stringify(x3511[0]));

    if (!isFile(cfg.fxcPath)) {
      assert(true, 'compilerDiag skipped: no compiler binary (environment)');
      return;
    }
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'harness-fxc-diag-'));
    try {
      const include = path.join(tmp, 'ReShade.fxh');
      fs.writeFileSync(include, 'void PostProcessVS(uint id : SV_VertexID, out float4 p : SV_Position, out float2 t : TEXCOORD) { t = float2((id << 1) & 2, id & 2); p = float4(t * 2.0 - 1.0, 0.0, 1.0); }\n');
      const clean = path.join(tmp, 'clean.fx');
      fs.writeFileSync(clean, '#include "ReShade.fxh"\ntexture2D tLocal { Width = 8; Height = 8; Format = RGBA8; };\nsampler2D sLocal { Texture = tLocal; };\nfloat4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return tex2D(sLocal, uv); }\ntechnique T { pass { VertexShader = PostProcessVS; PixelShader = PS; } }\n');
      const feedback = path.join(tmp, 'feedback.fx');
      fs.writeFileSync(feedback, '#include "ReShade.fxh"\ntexture2D fb { Width = 8; Height = 8; Format = RGBA8; };\nsampler2D sFB { Texture = fb; };\nfloat4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return tex2D(sFB, uv) * 0.5; }\ntechnique T { pass { VertexShader = PostProcessVS; PixelShader = PS; RenderTarget = fb; } }\n');
      const warn = path.join(tmp, 'warn.fx');
      fs.writeFileSync(warn, '#include "ReShade.fxh"\ntexture2D tLocal { Width = 8; Height = 8; Format = RGBA8; };\nsampler2D sLocal { Texture = tLocal; };\nfloat4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target { float x = tex2D(sLocal, uv); return x; }\ntechnique T { pass { VertexShader = PostProcessVS; PixelShader = PS; } }\n');

      const runFxc = (file: string) => spawnSync(cfg.fxcPath, ['--validate', '--hlsl', '--shader-model', '50', '-I', tmp, file], { encoding: 'utf8' });
      const cleanRes = runFxc(clean);
      assert(cleanRes.status === 0, 'clean effect: exit 0', `status=${cleanRes.status} stderr=${cleanRes.stderr}`);
      assert((cleanRes.stderr ?? '').trim() === '', 'clean effect: no diagnostics', cleanRes.stderr);
      const fbRes = runFxc(feedback);
      assert(fbRes.status === 2, 'feedback-loop effect (X3020): exit 2', `status=${fbRes.status}`);
      assert((fbRes.stderr ?? '').includes('X3020'), 'feedback-loop effect: X3020 surfaced on stderr', fbRes.stderr);
      const warnRes = runFxc(warn);
      assert(warnRes.status === 0, 'warnings-only effect (X3206): exit 0', `status=${warnRes.status} stderr=${warnRes.stderr}`);
      assert((warnRes.stderr ?? '').includes('X3206'), 'warnings-only effect: X3206 surfaced on stderr', warnRes.stderr);
      // --dump-textures contract: scope-mangled names, resolved dims, annotations.
      const dumpFile = path.join(tmp, 'dump.txt');
      const nsFile = path.join(tmp, 'ns.fx');
      fs.writeFileSync(nsFile, '#include "ReShade.fxh"\nnamespace NS { texture2D named { Width = 800 / 2; Height = 300; Format = R16F; }; }\nsampler2D sNS { Texture = NS::named; };\ntexture2D pooledScratch < pooled = true; > { Width = 8; Height = 8; Format = RGBA8; };\nfloat4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return tex2D(sNS, uv); }\ntechnique T { pass { VertexShader = PostProcessVS; PixelShader = PS; } }\n');
      const dumpRes = spawnSync(cfg.fxcPath, ['--validate', '--hlsl', '--shader-model', '50', '-I', tmp, '--dump-textures', dumpFile, nsFile], { encoding: 'utf8' });
      assert(dumpRes.status === 0, 'dump run: exit 0', dumpRes.stderr);
      const dumpText = isFile(dumpFile) ? fs.readFileSync(dumpFile, 'utf8') : '';
      const decls = parseTextureDump(dumpText, 'ns.fx');
      const named = decls.find((d) => d.name === 'named');
      assert(!!named, 'dump contains namespaced texture');
      assert(named!.uniqueName === 'V__NS__named', 'unique name is scope-mangled', named!.uniqueName);
      assert(named!.width === 400 && named!.height === 300, 'dimensions const-folded by the parser', `${named!.width}x${named!.height}`);
      const pooledDecl = decls.find((d) => d.name === 'pooledScratch');
      assert(!!pooledDecl && pooledDecl.pooled, 'pooled annotation captured');
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });

  // ------------------------------------------------------ 19. versionGuard
  // Deterministic classification of intentional minimum-ReShade-version
  // `#error` guards in stress version-range permutations, plus the preprocessor
  // diagnostic parsing they depend on.
  await run('versionGuard', () => {
    const guardMsg = 'Outdated ReShade installation - ReShade 5.1+ is required';
    const otherMsg = 'This effect requires the optional add-on "Foo" to be installed';
    const mk = (raw: string) => parseDiagnostics(raw)[0];
    const guardRun = {
      ok: false,
      diagnostics: [mk(`fxh/lib.fxh(19, 2): preprocessor error: ${guardMsg}`)],
    };
    const doubledGuardRun = {
      ok: false,
      diagnostics: parseDiagnostics(
        `fxh/lib.fxh(19, 2): preprocessor error: ${guardMsg}\nfxh/lib.fxh(19, 2): preprocessor error: ${guardMsg}`),
    };
    const addOnRun = {
      ok: false,
      diagnostics: [mk(`fxh/lib.fxh(19, 2): preprocessor error: ${otherMsg}`)],
    };
    const parserErrRun = {
      ok: false,
      diagnostics: [mk(`lib.fx(5, 7): error X3004: undeclared identifier 'foo'`)],
    };
    const mixedRun = {
      ok: false,
      diagnostics: [mk(`fxh/lib.fxh(19, 2): preprocessor error: ${guardMsg}`), mk(`lib.fx(5, 7): error X3004: undeclared identifier 'foo'`)],
    };
    const okRun = { ok: true, diagnostics: [] as Diagnostic[] };

    assert(isExpectedVersionGuardSkip(guardRun, true, true), 'version-guard + clean-at-default + version scenario => expected skip');
    assert(isExpectedVersionGuardSkip(doubledGuardRun, true, true), 'doubled preprocessor lines dedupe and still classify');
    assert(!isExpectedVersionGuardSkip(guardRun, false, true), 'fails at default version too => genuine defect, never skipped');
    assert(!isExpectedVersionGuardSkip(guardRun, true, false), 'non-version scenario (e.g. resolution extremes) => never skipped');
    assert(!isExpectedVersionGuardSkip(addOnRun, true, true), 'unrelated #error wording (no ReShade version requirement) => never skipped');
    assert(!isExpectedVersionGuardSkip(parserErrRun, true, true), 'parser error (X-code) => never skipped');
    assert(!isExpectedVersionGuardSkip(mixedRun, true, true), 'guard mixed with a genuine error => never skipped');
    assert(!isExpectedVersionGuardSkip(okRun, true, true), 'passing run => not a skip');
    assert(isVersionGuardDiagnostic(mk(`a.fx(1, 1): preprocessor error: ReShade version too old! Please update!`)), 'lilium-style guard message classified');
    assert(!isVersionGuardDiagnostic(mk(`a.fx(1, 1): preprocessor error: unknown preprocessor directive`)), 'preprocessor directive error is not a version guard');
  });

  // ---------------------------------------------------- 20. warningAllowlist
  // Group/file-scoped matching of compiler-warning allowlist entries.
  await run('warningAllowlist', () => {
    const entries: Parameters<typeof isCompileWarningAllowlisted>[0] = [
      { group: 'A', file: 'A/lib.fxh', rule: 'COMPILE-WARNING:preprocessor', reason: 'test' },
      { group: 'A', file: '*', rule: 'COMPILE-WARNING:X3571', reason: 'test' },
    ];
    assert(isCompileWarningAllowlisted(entries, 'A', 'preprocessor', 'A/lib.fxh'), 'exact file match');
    assert(isCompileWarningAllowlisted(entries, 'A', 'preprocessor', 'pkg/A/lib.fxh'), 'suffix file match');
    assert(!isCompileWarningAllowlisted(entries, 'A', 'preprocessor', 'B/lib.fxh'), 'other file not matched');
    assert(!isCompileWarningAllowlisted(entries, 'B', 'preprocessor', 'A/lib.fxh'), 'other group not matched');
    assert(isCompileWarningAllowlisted(entries, 'A', 'X3571', 'anywhere.fx'), 'wildcard file with specific code');
    assert(!isCompileWarningAllowlisted(entries, 'A', 'X3572', 'anywhere.fx'), 'unlisted code not matched');
    assert(!isCompileWarningAllowlisted(entries, 'B', 'preprocessor', 'B/lib.fxh'), 'wildcard rule does not cross groups');

    const findings = [
      { rule: 'NUMERIC-DIV-BY-LITERAL-ZERO', severity: 'error', category: 'numerics', file: 'pkg/A/lib.fxh', line: 3, column: 1, message: 'zero', snippet: '1 / 0', contextHash: 'abc' },
      { rule: 'NUMERIC-DIV-BY-LITERAL-ZERO', severity: 'error', category: 'numerics', file: 'B/lib.fxh', line: 4, column: 1, message: 'zero', snippet: '1 / 0', contextHash: 'abc' },
      { rule: 'NUMERIC-LOG-NONPOSITIVE', severity: 'warning', category: 'numerics', file: 'A/lib.fxh', line: 5, column: 1, message: 'log', snippet: 'log(0)', contextHash: 'different' },
    ] as const;
    const scoped = [
      { group: 'A', file: 'A/lib.fxh', rule: 'NUMERIC-DIV-BY-LITERAL-ZERO', reason: 'suffix + context', contextHash: 'abc' },
      { group: 'A', file: '*', rule: 'NUMERIC-LOG-NONPOSITIVE', reason: 'wildcard file' },
    ];
    const applied = applyAllowlist(findings as never, scoped as never, 'A');
    assert(applied.allowlistedCount === 2, 'indexed finding allowlist preserves suffix, wildcard and context matching');
    assert(applied.findings[0].allowlisted === true && applied.findings[1].allowlisted !== true, 'finding allowlist remains group/file scoped');
  });

  // -------------------------------------------------------- 21. computeRules
  // PERF-BARRIER-IN-LOOP / PERF-ATOMIC-IN-LOOP / PERF-GROUPSHARED-FOOTPRINT:
  // fire only inside compute-reachable loop bodies; stay silent on dead code,
  // pixel-side code, strings and comments; groupshared sizes resolve for
  // scalar, product-literal and non-literal dimensions; nested loops dedupe;
  // do-while bodies are scanned (loopSpans alone would miss them), including
  // the braceless `do stmt; while (...)` form; braces inside strings/comments
  // never truncate or extend a loop span (hardened matchBrace).
  await run('computeRules', () => {
    const unit = `#line 1 "compute.fx"
texture2D tSrc { Width = 64; Height = 64; Format = RGBA8; };
storage2D stOut { Texture = tSrc; };
groupshared uint gsCounter;
groupshared float gsTile[4 * 8];
groupshared float gsUnknown[COMPLEX_DIM];

// barrier(); atomicAdd(gsCounter, 0u);   <- comment decoys must stay silent
void atomicHelper()
{
        for (int k = 0; k < 3; k++) { atomicAdd(gsCounter, 2u); }
}
void workerCS(uint3 tid : SV_DispatchThreadID)
{
        float acc = 0;
        for (int k = 0; k < 4; k++)
        {
                acc += k;
                if (k == 2) { barrier(); }
                atomicAdd(gsCounter, 1u);
        }
        while (acc > 1000000.0) { acc -= 1.0; }
        atomicHelper();
        tex2Dstore(stOut, int2(tid.xy), float4(acc, 0, 0, 1));
}
void nestedCS(uint3 tid : SV_DispatchThreadID)
{
        for (int i = 0; i < 2; i++)
        {
                for (int j = 0; j < 2; j++)
                {
                        groupMemoryBarrier();
                }
        }
}
void deadCS(uint3 tid : SV_DispatchThreadID)
{
        for (int k = 0; k < 2; k++) { barrier(); }
}
float4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
        for (int k = 0; k < 2; k++) { }
        return tex2D(tSrc, uv);
}
technique T { pass { ComputeShader = workerCS<8, 8, 1>; } }
technique N { pass { ComputeShader = nestedCS<1, 1, 1>; } }
technique P { pass { VertexShader = PostProcessVS; PixelShader = PS; } }
`;
    const findings = analyzeUnit({ unitName: 'compute.fx', preprocessed: unit, scenario: {} as never, scenarioName: 'test' });
    const barriers = findings.filter((f) => f.rule === 'PERF-BARRIER-IN-LOOP');
    const atomics = findings.filter((f) => f.rule === 'PERF-ATOMIC-IN-LOOP');
    const footprints = findings.filter((f) => f.rule === 'PERF-GROUPSHARED-FOOTPRINT');
    assert(barriers.length === 2, 'two barrier findings (workerCS + nestedCS; dead/pixel/string/comment silent)', JSON.stringify(barriers.map((f) => `${f.file}:${f.line}`)));
    assert(barriers.some((f) => f.line === 18), 'workerCS barrier maps to original line 18');
    assert(atomics.length === 2, 'two atomic findings (workerCS inline + helper via call graph)', JSON.stringify(atomics.map((f) => `${f.file}:${f.line}`)));
    assert(footprints.length === 1, 'one footprint finding per unit');
    assert(footprints[0].message.includes('3 groupshared object(s)'), 'footprint counts all three declarations', footprints[0].message);
    assert(footprints[0].message.includes('132 bytes'), 'footprint sizes: scalar 4 + product-literal 4*8*4 = 132', footprints[0].message);
    assert(footprints[0].message.includes('1 declaration(s) with non-literal size/type'), 'non-literal dimension counted as unknown', footprints[0].message);

    // parseModule comment hardening: comment content must never be misread as
    // declarations (regression: `// foo(); <- note` spawned a phantom function
    // named from comment text and swallowed the next real function).
    const commented = `#line 1 "commented.fx"
// init(); atomicAdd(x, 1u); <- words here used to become a fake function
void realFn() { }
`;
    const cm = parseModule(commented, 'commented.fx');
    assert(cm.functions.length === 1 && cm.functions[0].name === 'realFn', 'comment content cannot spawn phantom functions or swallow the next declaration', JSON.stringify(cm.functions.map((f) => f.name)));

    // do-while coverage: the do-body is scanned even though the shared
    // loopSpans helper only associates the trailing `while (...)` condition
    // span with a do-loop (gap found by the H9 permutation stress tool).
    const doUnit = `#line 1 "doloop.fx"
texture2D tSrc { Width = 8; Height = 8; };
storage2D stOut { Texture = tSrc; };
groupshared uint gsX;
void deadDo(uint3 tid : SV_DispatchThreadID)
{
        int k = 0;
        do { barrier(); k++; } while (k < 2);
        tex2Dstore(stOut, int2(tid.xy), 0);
}
void liveDo(uint3 tid : SV_DispatchThreadID)
{
        int k = 0;
        do { atomicAdd(gsX, 1u); k++; } while (k < 2);
        tex2Dstore(stOut, int2(tid.xy), 0);
}
technique T { pass { ComputeShader = liveDo<1, 1, 1>; } }
`;
    const doFindings = analyzeUnit({ unitName: 'doloop.fx', preprocessed: doUnit, scenario: {} as never, scenarioName: 'test' });
    assert(doFindings.filter((f) => f.rule === 'PERF-BARRIER-IN-LOOP').length === 0, 'do-while in dead compute stays silent');
    assert(doFindings.filter((f) => f.rule === 'PERF-ATOMIC-IN-LOOP').length === 1, 'do-while body atomic fires once', JSON.stringify(doFindings.filter((f) => f.rule === 'PERF-ATOMIC-IN-LOOP').map((f) => f.snippet)));

    // braceless do-while (legal FX: the vendored parser accepts any single
    // statement as a do-body) is scanned like the braced form.
    const bareUnit = `#line 1 "baredo.fx"
texture2D tSrc { Width = 8; Height = 8; };
storage2D stOut { Texture = tSrc; };
groupshared uint gsX;
void liveBare(uint3 tid : SV_DispatchThreadID)
{
        int k = 0;
        do barrier(); while (k < 2);
        tex2Dstore(stOut, int2(tid.xy), 0);
}
void deadBare(uint3 tid : SV_DispatchThreadID)
{
        int k = 0;
        do atomicAdd(gsX, 1u); while (k < 2);
        tex2Dstore(stOut, int2(tid.xy), 0);
}
technique T { pass { ComputeShader = liveBare<1, 1, 1>; } }
`;
    const bareFindings = analyzeUnit({ unitName: 'baredo.fx', preprocessed: bareUnit, scenario: {} as never, scenarioName: 'test' });
    assert(bareFindings.filter((f) => f.rule === 'PERF-BARRIER-IN-LOOP').length === 1, 'braceless do-while body fires once (live)');
    assert(bareFindings.filter((f) => f.rule === 'PERF-ATOMIC-IN-LOOP').length === 0, 'braceless do-while in dead compute stays silent');

    // Braces inside strings/comments never truncate or extend a loop span
    // (hardened matchBrace; regression guard for the shared-helper fix).
    const strUnit = `#line 1 "strbrace.fx"
texture2D tSrc { Width = 8; Height = 8; };
storage2D stOut { Texture = tSrc; };
void w(uint3 tid : SV_DispatchThreadID)
{
        for (int k = 0; k < 2; k++) { string s = "}"; /* { */ barrier(); }
        tex2Dstore(stOut, int2(tid.xy), 0);
}
technique T { pass { ComputeShader = w<1, 1, 1>; } }
`;
    const strFindings = analyzeUnit({ unitName: 'strbrace.fx', preprocessed: strUnit, scenario: {} as never, scenarioName: 'test' });
    assert(strFindings.filter((f) => f.rule === 'PERF-BARRIER-IN-LOOP').length === 1, 'barrier after brace-bearing string/comment in loop body is still found');
  });

  // -------------------------------------------------------- 22. metricsStats
  // median/MAD statistics, robust compile-time metric assembly, the
  // compileTimeMedian threshold (with its absolute floor), and the
  // loadTextureDump error callback (read failures are reported, not silent).
  await run('metricsStats', () => {
    assert(median([3, 1, 2]) === 2, 'median odd, unsorted');
    assert(median([4, 1, 3, 2]) === 2.5, 'median even');
    assert(median([5]) === 5, 'median single');
    assert(Number.isNaN(median([])), 'median empty -> NaN (guarded by callers)');
    assert(mad([1, 2, 3]) === 1, 'mad basic');
    assert(mad([10]) === 0, 'mad single -> 0');
    assert(mad([1, 1, 1, 100]) === 0, 'mad robust to single outlier');
    assert(mad([1, 2, 3, 4]) === 1, 'mad even length');

    const runs: Pick<CompileRun, 'ok' | 'durationMs'>[] = [
      { ok: true, durationMs: 100 }, { ok: true, durationMs: 102 }, { ok: true, durationMs: 98 },
      { ok: false, durationMs: 3 },  // failed parse: unrepresentatively fast
    ];
    const st = compileTimeStats(runs);
    assert(st !== null && st.medianMs === 100 && st.madMs === 2 && st.samples === 3, 'compileTimeStats filters failed runs');
    const st2 = compileTimeStats([{ ok: false, durationMs: 7 }, { ok: false, durationMs: 9 }]);
    assert(st2 !== null && st2.medianMs === 8 && st2.samples === 2, 'compileTimeStats falls back when all fail');
    assert(compileTimeStats([]) === null, 'compileTimeStats empty -> null');
    const a = compileTimeStats([{ ok: true, durationMs: 5 }, { ok: true, durationMs: 1 }, { ok: true, durationMs: 9 }]);
    const b = compileTimeStats([{ ok: true, durationMs: 9 }, { ok: true, durationMs: 1 }, { ok: true, durationMs: 5 }]);
    assert(a !== null && b !== null && a.medianMs === b.medianMs && a.madMs === b.madMs, 'order-independent (deterministic)');

    // metricSetOf: timing-only when no perf, backward-compatible with no runs.
    const timingOnly = metricSetOf(null, 500, runs);
    assert(timingOnly.compileTimeMsTotal === 500 && timingOnly.compileTimeMsMedian === 100 && timingOnly.compileTimeMsMad === 2, 'timing-only metric set carries median stats');
    const legacy = metricSetOf(null, 500);
    assert(Object.keys(legacy).length === 1 && legacy.compileTimeMsTotal === 500, 'no runs -> legacy single-key metric set (backward compatible)');
    const full = metricSetOf(null, 0, runs); // perf=null keeps it small; keys checked on timing part
    assert('compileTimeMsMedian' in full, 'median key present when runs supplied');

    // External frame-time ingestion must discard configured warm-up samples
    // and enforce the configured minimum on the remaining valid measurements.
    const legacyFrameTimes = Array.from({ length: 10 }, () => '16.0').join('\n');
    const legacyIngest = ingestFrametimes(legacyFrameTimes);
    assert(
      legacyIngest !== null && legacyIngest.samples === 10 && legacyIngest.warmupSamplesDiscarded === 0,
      'frame-time ingest retains the standalone 10-sample, zero-warmup default',
    );

    const measuredFrameTimes = [
      'frame_ms',
      ...Array.from({ length: 10 }, () => '1000.0'),
      ...Array.from({ length: 60 }, (_, i) => String(16 + (i % 3))),
    ].join('\n');
    const measuredIngest = ingestFrametimes(measuredFrameTimes, {
      minimumSamples: 60,
      warmupSamples: 10,
    });
    assert(
      measuredIngest !== null
        && measuredIngest.samples === 60
        && measuredIngest.warmupSamplesDiscarded === 10
        && measuredIngest.meanMs === 17
        && measuredIngest.p99Ms === 18,
      'frame-time ingest excludes the 10-sample warm-up before calculating statistics',
    );

    const currentTimingPolicy = {
      externalTimingPolicyVersion: 2,
      externalTimingMinimumSamples: 60,
      externalTimingWarmupSamples: 10,
    };
    assert(
      externalFrametimePolicyMatches(currentTimingPolicy, { ...currentTimingPolicy }),
      'frame-time baselines compare when warm-up and measured-sample policies match',
    );
    assert(
      !externalFrametimePolicyMatches(currentTimingPolicy, {
        externalTimingMinimumSamples: 10,
        externalTimingWarmupSamples: 0,
      }),
      'legacy frame-time baselines without a policy version are not comparable',
    );
    assert(
      !externalFrametimePolicyMatches(currentTimingPolicy, {
        ...currentTimingPolicy,
        externalTimingMinimumSamples: 120,
      }),
      'frame-time baselines with a different measured-sample minimum are not comparable',
    );
    assert(
      !externalFrametimePolicyMatches(currentTimingPolicy, {
        ...currentTimingPolicy,
        externalTimingWarmupSamples: 30,
      }),
      'frame-time baselines with a different warm-up policy are not comparable',
    );

    const tooFewFrameTimes = Array.from({ length: 69 }, () => '16.0').join('\n');
    assert(
      ingestFrametimes(tooFewFrameTimes, { minimumSamples: 60, warmupSamples: 10 }) === null,
      'frame-time ingest rejects fewer than 60 measured samples after warm-up',
    );

    // Texture footprint model: semantic-bound (runtime-provided) textures
    // contribute zero effect-owned memory; ordinary declarations count
    // declared/fallback dimensions x format bytes (+33% mip chains).
    assert(isRuntimeProvidedTexture('COLOR') && isRuntimeProvidedTexture('DEPTH'), 'COLOR/DEPTH semantics are runtime-provided');
    assert(isRuntimeProvidedTexture(' COLOR '), 'semantic matching trims whitespace');
    assert(isRuntimeProvidedTexture('SV_TARGET0'), 'any non-empty semantic is runtime-provided');
    assert(!isRuntimeProvidedTexture(null) && !isRuntimeProvidedTexture('') && !isRuntimeProvidedTexture('   '), 'no/blank semantic is effect-owned');
    const bpfSelftest = { RGBA8: 4, R8: 1, RG8: 2 } as Record<string, number>;
    assert(textureAllocationBytes(1920, 1080, 1, 'RGBA8', null, bpfSelftest) === 8294400, '1080p RGBA8 allocation is exact');
    assert(textureAllocationBytes(64, 64, 1, 'R8', null, bpfSelftest) === 4096, '64x64 R8 allocation is exact');
    assert(textureAllocationBytes(400, 255, 3, 'R32U', null, bpfSelftest) === 400 * 255 * 3 * 4, '3D depth multiplies; unknown format falls back to 4');
    assert(textureAllocationBytes(100, 100, 1, 'RGBA8', 2, bpfSelftest) === Math.round(100 * 100 * 4 * 1.33), 'mip chain counts +33%');
    assert(textureAllocationBytes(10, 10, 1, null, null, bpfSelftest) === 400, 'null format defaults to RGBA8');

    // Performance-baseline persistence policy: a passing comparison refreshes
    // the stored baseline; a FAILING comparison must preserve it so a
    // persistent regression stays visible (mirrors the golden-mismatch flow).
    assert(shouldPersistPerfBaseline(0), 'no failed comparisons -> baseline refreshes (drift absorbed)');
    assert(!shouldPersistPerfBaseline(1), '1 failed comparison -> baseline preserved');
    assert(!shouldPersistPerfBaseline(3), 'multiple failed comparisons -> baseline preserved');

    // compileTimeMedian threshold: percent + absolute floor both required.
    // Hoisted to a single named const (H5 pitfall note (3)); one threshold
    // object drives all four cases, incl. the floor (reused, not duplicated).
    const th = { compileTimeMedian: { maxRegressionPercent: 30, absoluteFloorMs: 5 } };
    const passCase = compareMetrics({ compileTimeMsMedian: 130 }, { compileTimeMsMedian: 100 }, th);
    assert(passCase[0].verdict === 'pass', '+30% exactly at threshold does not fail');
    const failCase = compareMetrics({ compileTimeMsMedian: 140 }, { compileTimeMsMedian: 100 }, th);
    assert(failCase[0].verdict === 'fail', '+40% beyond threshold fails');
    const floorCase = compareMetrics({ compileTimeMsMedian: 102 }, { compileTimeMsMedian: 100 }, th);
    assert(floorCase[0].verdict === 'pass', '+2% under the percent threshold passes');
    const noRuleCase = compareMetrics({ compileTimeMsMad: 9 }, { compileTimeMsMad: 3 }, th);
    assert(noRuleCase[0].verdict === 'pass' && noRuleCase[0].threshold === 'no threshold configured', 'MAD itself is informational (no rule)');

    // Branch-in-loop diagnostics must be loop-specific. An unrolled helper
    // loop in the same entrypoint must not hide branching inside a separate
    // ordinary loop (regression: previous code checked only aggregate unrolls).
    const branchLoopUnit = `float4 PS(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float x = 0.0;
    [loop] for (int i = 0; i < 8; ++i) { if (x > 0.5) x -= 0.1; else x += 0.1; }
    [unroll] for (int j = 0; j < 4; ++j) { x += 0.01; }
    return float4(x, x, x, 1.0);
}
technique BranchLoopRegression { pass { VertexShader = PostProcessVS; PixelShader = PS; } }
`;
    const branchModule = parseModule(branchLoopUnit, 'branch-loop.fx');
    const branchPerf = analyzePerf({
      preprocessed: branchLoopUnit,
      module: branchModule,
      mapperFileFor: (line) => ({ file: 'branch-loop.fx', line }),
      textureFootprintBytes: 0,
    });
    assert(branchPerf.warnings.some((f) => f.rule === 'PERF-BRANCH-IN-LOOP'), 'non-unrolled loop branch is reported even when the function also contains an unrolled loop');

    // Reverse the source order as well: the prior [unroll] attribute must not
    // leak forward to the ordinary loop through a broad look-behind window.
    const reverseLoopUnit = `float4 PSReverse(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float x = 0.0;
    [unroll] for (int j = 0; j < 4; ++j) { x += 0.01; }
    [loop] for (int i = 0; i < 8; ++i) { if (x > 0.5) x -= 0.1; else x += 0.1; }
    return float4(x, x, x, 1.0);
}
technique BranchLoopReverse { pass { VertexShader = PostProcessVS; PixelShader = PSReverse; } }
`;
    const reversePerf = analyzePerf({
      preprocessed: reverseLoopUnit,
      module: parseModule(reverseLoopUnit, 'branch-loop-reverse.fx'),
      mapperFileFor: (line) => ({ file: 'branch-loop-reverse.fx', line }),
      textureFootprintBytes: 0,
    });
    assert(reversePerf.warnings.some((f) => f.rule === 'PERF-BRANCH-IN-LOOP'), 'a preceding unrolled loop does not mark the following ordinary loop as unrolled');

    // Mutually exclusive implementation dispatch is costed as the
    // worst branch, while condition calls and independent if statements
    // remain additive. A helper reached both before and inside a dispatch
    // is counted once, matching the call-graph's unique-function contract.
    const exclusiveDispatchUnit = `float SharedCost() { return sqrt(4.0); }
bool DispatchCondition() { return max(1.0, 0.0) > 0.0; }
float ChoiceA() { return pow(2.0, 2.0); }
float ChoiceB() { return sin(2.0); }
float ChoiceC() { return abs(2.0); }
float SequentialA() { return cos(2.0); }
float SequentialB() { return ceil(2.0); }
float4 PSDispatch(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float value = SharedCost();
    if (DispatchCondition())
    {
        value += SharedCost() + ChoiceA();
    }
    else if (p.x > 1.0)
    {
        value += SharedCost() + ChoiceB();
    }
    else
    {
        value += SharedCost() + ChoiceC();
    }
    if (p.y > 1.0) value += SequentialA();
    if (p.x > 2.0) value += SequentialB();
    return float4(value, 0.0, 0.0, 1.0);
}
technique ExclusiveDispatch { pass { VertexShader = PostProcessVS; PixelShader = PSDispatch; } }
`;
    const exclusiveDispatch = analyzePerf({
      preprocessed: exclusiveDispatchUnit,
      module: parseModule(exclusiveDispatchUnit, 'exclusive-dispatch.fx'),
      mapperFileFor: (line) => ({ file: 'exclusive-dispatch.fx', line }),
      textureFootprintBytes: 0,
    });
    // sqrt + max + one of pow/sin/abs + cos + ceil = five math intrinsics.
    assert(exclusiveDispatch.totals.estimatedAluWeight === 5,
      'if/else-if/else helpers use the worst branch, not the sum; condition/common and sequential calls remain additive',
      String(exclusiveDispatch.totals.estimatedAluWeight));

    const sequentialDispatchUnit = `float SequentialA() { return cos(2.0); }
float SequentialB() { return ceil(2.0); }
float4 PSSequential(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float value = 0.0;
    if (p.x > 1.0) value += SequentialA();
    if (p.y > 1.0) value += SequentialB();
    return float4(value, 0.0, 0.0, 1.0);
}
technique SequentialIfs { pass { VertexShader = PostProcessVS; PixelShader = PSSequential; } }
`;
    const sequentialDispatch = analyzePerf({
      preprocessed: sequentialDispatchUnit,
      module: parseModule(sequentialDispatchUnit, 'sequential-ifs.fx'),
      mapperFileFor: (line) => ({ file: 'sequential-ifs.fx', line }),
      textureFootprintBytes: 0,
    });
    assert(sequentialDispatch.totals.estimatedAluWeight === 2,
      'independent if statements are not treated as mutually exclusive',
      String(sequentialDispatch.totals.estimatedAluWeight));

    // Sequential branch groups must preserve feasible path combinations while
    // counting each reachable helper once per execution path.
    const combinedDispatchUnit = `float CombinedA() { return pow(2.0, 2.0); }
float CombinedB() { return sin(2.0); }
float4 PSCombined(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float value = 0.0;
    if (p.x > 1.0) { value += CombinedA(); }
    else { value += CombinedB(); }
    if (p.y > 1.0) { value += CombinedA(); }
    return float4(value, 0.0, 0.0, 1.0);
}
technique CombinedDispatch { pass { VertexShader = PostProcessVS; PixelShader = PSCombined; } }
`;
    const combinedDispatch = analyzePerf({
      preprocessed: combinedDispatchUnit,
      module: parseModule(combinedDispatchUnit, 'combined-dispatch.fx'),
      mapperFileFor: (line) => ({ file: 'combined-dispatch.fx', line }),
      textureFootprintBytes: 0,
    });
    assert(combinedDispatch.totals.estimatedAluWeight === 2,
      'sequential branch groups retain B-then-A path combinations without double-counting A',
      String(combinedDispatch.totals.estimatedAluWeight));

    // Nested dispatches remain mutually exclusive even beneath a guard block.
    const nestedExclusiveUnit = `float OuterGate() { return max(1.0, 0.0); }
float InnerGate() { return min(1.0, 0.0); }
float NestedA() { return pow(2.0, 2.0); }
float NestedB() { return sin(2.0); }
float NestedC() { return abs(2.0); }
float4 PSNested(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float value = 0.0;
    if (OuterGate() > 0.0)
    {
        if (InnerGate() > 0.0) { value += NestedA(); }
        else if (p.x > 1.0) { value += NestedB(); }
        else { value += NestedC(); }
    }
    return float4(value, 0.0, 0.0, 1.0);
}
technique NestedExclusive { pass { VertexShader = PostProcessVS; PixelShader = PSNested; } }
`;
    const nestedExclusive = analyzePerf({
      preprocessed: nestedExclusiveUnit,
      module: parseModule(nestedExclusiveUnit, 'nested-exclusive.fx'),
      mapperFileFor: (line) => ({ file: 'nested-exclusive.fx', line }),
      textureFootprintBytes: 0,
    });
    assert(nestedExclusive.totals.estimatedAluWeight === 3,
      'nested guard and implementation dispatches sum condition costs and the worst mutually exclusive arm',
      String(nestedExclusive.totals.estimatedAluWeight));

    // Loop-aware duplicate-sample detection (PERF-REDUNDANT-SAMPLE):
    // textually identical sample expressions are only potentially redundant
    // when their occurrences share the SAME innermost enclosing loop (or are
    // all loop-free). Three regression oracles pin the rule:
    //  (1) same-loop duplicates are still reported (the true-positive case
    //      the rule exists for);
    //  (2) the split-unroll mirror pair (two sibling loops carrying the
    //      identical fetch, the X3511 mitigation shape) is NOT reported -
    //      the loop index differs between the occurrences, so the runtime
    //      coordinates are not proven equal;
    //  (3) the per-mode branch shape (identical fetch in different mode
    //      loops, e.g. EFX_CA_Source's Spectral Dispersion vs Spectral
    //      Fringe loops) is NOT reported - the branches are mutually
    //      exclusive.
    const dupTruePositiveUnit = `sampler2D sampDup { Texture = texDup; };
float4 PSDup(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float3 a = 0.0;
    for (int i = 0; i < 8; ++i)
    {
        a += tex2Dlod(sampDup, float4(uv, 0.0, 0.0)).rgb;
        a += tex2Dlod(sampDup, float4(uv, 0.0, 0.0)).rgb;
    }
    return float4(a, 1.0);
}
technique DupTrue { pass { VertexShader = PostProcessVS; PixelShader = PSDup; } }
`;
    const dupTruePositive = analyzePerf({
      preprocessed: dupTruePositiveUnit,
      module: parseModule(dupTruePositiveUnit, 'dup-true.fx'),
      mapperFileFor: (line) => ({ file: 'dup-true.fx', line }),
      textureFootprintBytes: 0,
    });
    assert(dupTruePositive.warnings.some((f) => f.rule === 'PERF-REDUNDANT-SAMPLE'), 'same-loop duplicate sample expressions are still reported');

    const dupSplitUnrollUnit = `sampler2D sampSplit { Texture = texSplit; };
float4 PSSplit(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float3 a = 0.0;
    [unroll]
    for (int j = 1; j <= 10; ++j)
    {
        float2 off = float2(0.1 * j, 0.0);
        a += tex2D(sampSplit, uv + off).rgb + tex2D(sampSplit, uv - off).rgb;
    }
    [unroll]
    for (int j2 = 0; j2 < 10; ++j2)
    {
        float2 off = float2(0.1 * (11 + j2), 0.0);
        a += tex2D(sampSplit, uv + off).rgb + tex2D(sampSplit, uv - off).rgb;
    }
    return float4(a, 1.0);
}
technique DupSplit { pass { VertexShader = PostProcessVS; PixelShader = PSSplit; } }
`;
    const dupSplitUnroll = analyzePerf({
      preprocessed: dupSplitUnrollUnit,
      module: parseModule(dupSplitUnrollUnit, 'dup-split.fx'),
      mapperFileFor: (line) => ({ file: 'dup-split.fx', line }),
      textureFootprintBytes: 0,
    });
    assert(!dupSplitUnroll.warnings.some((f) => f.rule === 'PERF-REDUNDANT-SAMPLE'), 'identical fetches in two sibling loops (the split-unroll mirror shape) are not flagged');

    const dupModeBranchUnit = `sampler2D sampMode { Texture = texMode; };
float3 FetchAt(float2 uv)
{
    return tex2Dlod(sampMode, float4(uv, 0.0, 0.0)).rgb;
}
float4 PSMode(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float3 a = 0.0;
    if (uniformMode == 1)
    {
        [unroll] for (int i = 0; i < 7; ++i)
        {
            float2 sampleUV = uv + float2(0.01 * i, 0.0);
            a += tex2Dlod(sampMode, float4(sampleUV, 0.0, 0.0)).rgb;
        }
        return float4(a, 1.0);
    }
    [unroll] for (int k = 0; k < 8; ++k)
    {
        float2 sampleUV = uv + float2(0.01 * k, 0.0);
        a += tex2Dlod(sampMode, float4(sampleUV, 0.0, 0.0)).rgb;
    }
    return float4(a, 1.0);
}
technique DupMode { pass { VertexShader = PostProcessVS; PixelShader = PSMode; } }
`;
    const dupModeBranch = analyzePerf({
      preprocessed: dupModeBranchUnit,
      module: parseModule(dupModeBranchUnit, 'dup-mode.fx'),
      mapperFileFor: (line) => ({ file: 'dup-mode.fx', line }),
      textureFootprintBytes: 0,
    });
    assert(!dupModeBranch.warnings.some((f) => f.rule === 'PERF-REDUNDANT-SAMPLE'), 'identical fetches in mutually exclusive mode-branch loops are not flagged');

    // loadTextureDump onError: read failures surface through the callback.
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'harness-dumperr-'));
    try {
      const errs: string[] = [];
      assert(loadTextureDump(path.join(tmp, 'missing.dump'), 'e.fx', undefined, (m) => { errs.push(m); }) === null, 'missing dump -> null');
      assert(errs.length === 1 && errs[0].includes('could not be read'), 'missing dump reports via onError');
      const bad = path.join(tmp, 'bad.dump');
      fs.writeFileSync(bad, 'not a dump');
      assert(loadTextureDump(bad, 'e.fx', undefined, (m) => { errs.push(m); }) !== null, 'corrupt-but-readable dump parses to empty list, not null');
      assert(errs.length === 1, 'readable file does not fire the error callback');
      const good = path.join(tmp, 'good.dump');
      fs.writeFileSync(good, 'TEX\tV__t\tt\t\t8\t8\t1\t1\t0\t0\t');
      const decls = loadTextureDump(good, 'e.fx');
      assert(decls !== null && decls.length === 1 && decls[0].name === 't', 'valid dump still parses');
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });

  // ------------------------------------------------- cycle-6 contract pins
  await run('loggerJsonPurity', () => {
    // --json contract: stdout carries ONLY the final JSON object; every
    // console line (logs + step banners) routes to stderr. Regression oracle
    // for the cycle-6 fix: the logger previously wrote to stdout in every
    // mode, so `harness ... --json | jq` broke for every command.
    const origOut = process.stdout.write.bind(process.stdout);
    const origErr = process.stderr.write.bind(process.stderr);
    let out = '';
    let err = '';
    (process.stdout as unknown as { write: (s: string) => boolean }).write = (s) => { out += s; return true; };
    (process.stderr as unknown as { write: (s: string) => boolean }).write = (s) => { err += s; return true; };
    try {
      const jsonLogger = new Logger(null, 'selftest-json');
      jsonLogger.jsonMode = true;
      jsonLogger.info('json line');
      jsonLogger.step('json step');
      jsonLogger.warn('json warn');
      jsonLogger.error('json error');
      assert(out === '', 'jsonMode writes nothing to stdout', JSON.stringify(out));
      assert(err.includes('json line') && err.includes('== json step ==') && err.includes('json warn') && err.includes('json error'),
        'jsonMode routes every console line to stderr');
      const plain = new Logger(null, 'selftest-plain');
      plain.info('plain line');
      plain.step('plain step');
      assert(out.includes('plain line') && out.includes('== plain step =='), 'default mode keeps console output on stdout');
    } finally {
      (process.stdout as unknown as { write: (s: string) => boolean }).write = origOut;
      (process.stderr as unknown as { write: (s: string) => boolean }).write = origErr;
    }
  });

  await run('reportRelativeArtifacts', () => {
    // Artifact/report locations persisted into machine-readable output must be
    // Harness-root-relative with forward slashes (absolute host paths do not
    // reproduce across machines). Regression oracle for the cycle-6 fix.
    const cfgView = structuredClone(cfg) as ResolvedConfig;
    cfgView.root = path.join(path.sep, 'opt', 'harness');
    const p = harnessRelativePath(cfgView, path.join(path.sep, 'opt', 'harness', 'reports', 'latest', 'G.json'));
    assert(p === 'reports/latest/G.json', 'absolute report path becomes Harness-root-relative', p);
    const p2 = harnessRelativePath(cfgView, path.join(path.sep, 'opt', 'harness', 'sandbox', 'working', 'r'));
    assert(p2 === 'sandbox/working/r', 'sandbox artifact path becomes Harness-root-relative', p2);
    const p3 = harnessRelativePath(cfgView, path.join(path.sep, 'elsewhere', 'x'));
    assert(p3.startsWith('..'), 'outside-root path degrades to a readable relative escape', p3);
  });

  await run('sandboxRetention', () => {
    // Pipeline runs must reclaim old sandbox run directories (cycle-6):
    // keep the newest N per kind, never the live run, honor 0 as unbounded.
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'harness-retain-'));
    try {
      const sb = path.join(tmp, 'sandbox');
      const mk = (kind: string, name: string, ageMs: number) => {
        const full = path.join(sb, kind, name);
        fs.mkdirSync(full, { recursive: true });
        fs.writeFileSync(path.join(full, 'f.txt'), name);
        fs.utimesSync(full, new Date(Date.now() - ageMs), new Date(Date.now() - ageMs));
      };
      // run1 is the oldest (largest age), run5 the newest — matching the
      // natural creation order a sequence of pipeline runs produces.
      for (let i = 1; i <= 5; i++) { mk('working', `run${i}`, (6 - i) * 1000); mk('output', `run${i}`, (6 - i) * 1000); }
      const cfgView = structuredClone(cfg) as ResolvedConfig;
      cfgView.sandboxDir = sb;
      const removed = pruneSandboxRuns(cfgView, logger, 'run5', 2);
      assert(removed === 6, 'prunes 3 run directories per kind beyond the newest 2', String(removed));
      const leftWork = fs.readdirSync(path.join(sb, 'working')).sort();
      const leftOut = fs.readdirSync(path.join(sb, 'output')).sort();
      assert(JSON.stringify(leftWork) === JSON.stringify(['run4', 'run5']), 'newest working runs kept', leftWork.join(','));
      assert(JSON.stringify(leftOut) === JSON.stringify(['run4', 'run5']), 'newest output runs kept', leftOut.join(','));
      // The live run survives even when it is older than the retention cutoff.
      mk('working', 'ancient', 100_000);
      pruneSandboxRuns(cfgView, logger, 'ancient', 1);
      assert(fs.existsSync(path.join(sb, 'working', 'ancient')), 'the live run directory is never pruned');
      // keep <= 0 disables pruning entirely (documented escape hatch).
      mk('working', 'z1', 500);
      mk('working', 'z2', 400);
      const disabled = pruneSandboxRuns(cfgView, logger, 'z2', 0);
      assert(disabled === 0 && fs.existsSync(path.join(sb, 'working', 'z1')), 'keep 0 disables retention');
      // The shipped config plumbs the documented default (10 kept runs).
      assert((cfg.config.sandbox?.keepRuns ?? 10) === 10, 'shipped config keeps 10 run directories');
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });

  await run('pipelineTargetValidation', () => {
    // An unknown --target must abort before any side effect (cycle-6 hoist):
    // the pure resolver flags unknowns; runPipeline calls it before the
    // catalog gates and sandbox preparation.
    const mixed = resolvePipelineTargets(cfg, ['d3d9-sm30', 'no-such-target']);
    assert(mixed.unknown.length === 1 && mixed.unknown[0] === 'no-such-target', 'unknown --target is detected', mixed.unknown.join(','));
    assert(mixed.names.length === 2, 'valid names pass through unchanged');
    const all = resolvePipelineTargets(cfg, undefined);
    assert(all.unknown.length === 0 && all.names.length === Object.keys(cfg.targets.targets).length, 'no --target resolves to the full matrix');
  });

  await run('goldenPaths', () => {
    // Golden snapshots are shared across platforms. A Windows snapshot once
    // stored backslash separators, so every Windows run falsely reported all
    // effect paths as changed. The helper normalizes both separators.
    const rel = path.join('EchelonFX', 'Core', 'EchelonFX_Framework.fx');
    assert(goldenEffectPath(path.join('C:', 'Shaders'), path.join('C:', 'Shaders', rel)) === 'EchelonFX/Core/EchelonFX_Framework.fx',
      'golden path uses POSIX separators');
    // Explicit Windows-style input, independent of the host platform.
    assert(goldenEffectPath('C:\\Shaders', 'C:\\Shaders\\EchelonFX\\Core\\EchelonFX_Framework.fx') === 'EchelonFX/Core/EchelonFX_Framework.fx',
      'golden path normalizes Windows separators');
  });

  // ------------------------------------------------------------------ report
  // A filter that matches nothing would otherwise exit green without running
  // a single suite (a false-green hazard when scripted); the substring
  // semantics make an error wrong, so surface it as a loud warning.
  const executed = passed + failed;
  if (filter && executed === 0)
    logger.warn(`selftest filter '${filter}' matched no test suite; nothing ran`);
  logger.step(`selftest summary: ${passed} passed, ${failed} failed`);
  for (const f of failures) logger.error(`  FAIL ${f}`);
  return failed === 0 ? EXIT_OK : EXIT_FAILURES;
}

function readJson0(cfg: ResolvedConfig, runId: string): string {
  try {
    const r = readJson<{ gates: { gate: string; status: string; detail: string }[] }>(
      path.join(cfg.reportsDir, 'latest', 'MinimalValid.json'));
    return r.gates.filter((g) => g.status === 'fail').map((g) => `${g.gate}: ${g.detail}`).join('; ');
  } catch {
    return 'no report';
  }
}
