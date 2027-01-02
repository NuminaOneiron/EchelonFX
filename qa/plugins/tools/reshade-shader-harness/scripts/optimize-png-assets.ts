/**
 * Verify and losslessly optimize EchelonFX's shipped PNG textures.
 *
 * Dry-run by default. Pass --apply to atomically replace only files whose
 * optimized IDAT stream is smaller, preserving all non-IDAT chunks exactly.
 * Pass --check to verify the committed manifest without modifying assets.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';
import { optimizePngLosslessly } from '../tools/harness/src/png-optimizer.ts';

interface ManifestEntry {
  path: string;
  originalSha256: string;
  optimizedSha256: string;
  pixelSha256: string;
  metadataSha256: string;
  originalBytes: number;
  optimizedBytes: number;
  width: number;
  height: number;
  bitDepth: number;
  colorType: number;
  hasAlpha: boolean;
  optimizer: 'harness-zlib' | 'native-catalog';
  verified: true;
}

interface Manifest { version: 2; algorithm: 'native-catalog-rgba8+row-filter+deflate-level-9'; entries: ManifestEntry[]; }

function sha256(data: Buffer): string { return createHash('sha256').update(data).digest('hex'); }
function walk(dir: string): string[] {
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const full = path.join(dir, entry.name);
    return entry.isDirectory() ? walk(full) : entry.isFile() && entry.name.toLowerCase().endsWith('.png') ? [full] : [];
  }).sort();
}


const harnessRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const codebaseRoot = path.resolve(harnessRoot, '../../../..');
const textureRoot = path.join(codebaseRoot, 'Textures', 'EchelonFX');
const manifestPath = path.join(harnessRoot, 'config', 'png-optimization-manifest.json');
const args = new Set(process.argv.slice(2));
if ([...args].some((arg) => !['--apply', '--check'].includes(arg)) || (args.has('--apply') && args.has('--check'))) {
  process.stderr.write('Usage: optimize-png-assets.ts [--apply | --check]\n');
  process.exit(2);
}

if (!fs.existsSync(textureRoot)) throw new Error(`EchelonFX texture directory not found: ${textureRoot}`);
const files = walk(textureRoot);
if (files.length === 0) throw new Error('No EchelonFX PNG textures found');
const apply = args.has('--apply');
const check = args.has('--check');
const existingManifest = (check || apply) && fs.existsSync(manifestPath)
  ? JSON.parse(fs.readFileSync(manifestPath, 'utf8')) as Manifest
  : null;
const entries: ManifestEntry[] = [];
let sourceBytes = 0, outputBytes = 0, changed = 0;

for (const file of files) {
  const relative = path.relative(codebaseRoot, file).split(path.sep).join('/');
  const source = fs.readFileSync(file);
  const currentSha = sha256(source);
  const prior = existingManifest?.entries.find((item) => item.path === relative);
  // --apply is idempotent and may use the manifest as a content-addressed
  // cache: an exact recorded output hash means the original optimization is
  // already present, so avoid decoding/recompressing large untouched dirt
  // overlays merely to rewrite an identical manifest entry. --check always
  // performs the full sample/metadata verification below.
  if (apply && prior?.verified === true && prior.optimizedSha256 === currentSha
      && prior.optimizedBytes === source.length && (prior.optimizer === 'harness-zlib' || prior.optimizer === 'native-catalog')) {
    entries.push(prior);
    sourceBytes += prior.originalBytes;
    outputBytes += prior.optimizedBytes;
    process.stdout.write(`CACHED  ${String(source.length).padStart(10)} -> ${String(source.length).padStart(10)}  ${relative}\n`);
    continue;
  }
  const result = optimizePngLosslessly(source);
  // LUT atlas PNGs with a same-stem .cube are generated and optimized by
  // efx_catalog -> efx_texresize. Keep those native bytes: replacing them
  // with the JS encoder would invalidate the SHA-256 provenance embedded in
  // EchelonFX_LUTCatalog.fxh on the next catalog --check.
  const isCatalogManaged = relative.startsWith('Textures/EchelonFX/LUTs/')
    && fs.existsSync(path.join(path.dirname(file), `${path.basename(file, path.extname(file))}.cube`));
  const optimizer: ManifestEntry['optimizer'] = isCatalogManaged ? 'native-catalog' : 'harness-zlib';
  const output = isCatalogManaged ? source : result.data;
  if (!result.pixelSha256 || !result.metadataSha256 || result.width === undefined || result.height === undefined
      || result.bitDepth === undefined || result.colorType === undefined) {
    throw new Error(`${relative}: optimizer could not verify the PNG (${result.reason})`);
  }
  // The optimizer verifies reconstructed source samples and non-IDAT chunks
  // internally before returning a candidate; independent decoders are used
  // again after the batch has been applied.
  // Applying twice is idempotent: preserve the first pre-optimization source
  // fingerprint when the current bytes are already the recorded optimized file.
  const priorStillApplies = prior?.pixelSha256 === result.pixelSha256
    && prior?.metadataSha256 === result.metadataSha256
    && prior?.width === result.width && prior?.height === result.height
    && prior?.bitDepth === result.bitDepth && prior?.colorType === result.colorType;
  const entry: ManifestEntry = {
    path: relative,
    originalSha256: check ? '' : priorStillApplies ? prior.originalSha256 : currentSha,
    optimizedSha256: sha256(output),
    pixelSha256: result.pixelSha256,
    metadataSha256: result.metadataSha256,
    originalBytes: check ? 0 : priorStillApplies ? prior.originalBytes : source.length,
    optimizedBytes: output.length,
    width: result.width,
    height: result.height,
    bitDepth: result.bitDepth,
    colorType: result.colorType,
    hasAlpha: result.hasAlpha === true,
    optimizer,
    verified: true,
  };
  if (check) {
    const reference = existingManifest?.entries.find((item) => item.path === relative);
    const mismatches: string[] = [];
    if (!reference) {
      mismatches.push('missing manifest entry');
    } else {
      if (reference.optimizer !== entry.optimizer) mismatches.push('optimizer');
      // Validate the committed bytes, not a newly recompressed candidate.
      // zlib versions can emit different valid DEFLATE streams for the same
      // filtered samples; the pixel and metadata hashes below validate the
      // semantic image while this check pins the actual on-disk artifact.
      if (reference.optimizedSha256 !== currentSha) mismatches.push('fileSha256');
      if (reference.pixelSha256 !== entry.pixelSha256) mismatches.push('pixelSha256');
      if (reference.metadataSha256 !== entry.metadataSha256) mismatches.push('metadataSha256');
      if (reference.width !== entry.width) mismatches.push('width');
      if (reference.height !== entry.height) mismatches.push('height');
      if (reference.bitDepth !== entry.bitDepth) mismatches.push('bitDepth');
      if (reference.colorType !== entry.colorType) mismatches.push('colorType');
      if (reference.hasAlpha !== entry.hasAlpha) mismatches.push('hasAlpha');
    }
    if (mismatches.length > 0) {
      throw new Error(relative + ': manifest mismatch (' + mismatches.join(', ') + ')');
    }
    entry.originalSha256 = reference.originalSha256;
    entry.originalBytes = reference.originalBytes;
  } else if (apply && !isCatalogManaged && result.changed) {
    const stat = fs.statSync(file);
    const temp = `${file}.pngopt-${process.pid}.tmp`;
    try {
      fs.writeFileSync(temp, output, { mode: stat.mode });
      fs.chmodSync(temp, stat.mode);
      fs.renameSync(temp, file);
    } finally {
      try { fs.rmSync(temp, { force: true }); } catch { /* best-effort temp cleanup */ }
    }
    changed++;
  }
  sourceBytes += check && optimizer === 'native-catalog' ? source.length : check ? entry.originalBytes : source.length;
  outputBytes += output.length;
  entries.push(entry);
  process.stdout.write(`${isCatalogManaged ? 'NATIVE  ' : result.changed ? 'OPTIMIZE' : 'KEEP    '} ${String(source.length).padStart(10)} -> ${String(output.length).padStart(10)}  ${relative}\n`);
}

if (check && (existingManifest?.entries.length !== entries.length || existingManifest?.version !== 2
    || existingManifest?.algorithm !== 'native-catalog-rgba8+row-filter+deflate-level-9')) {
  throw new Error('PNG optimization manifest file count/version mismatch');
}
if (apply) {
  const manifest: Manifest = { version: 2, algorithm: 'native-catalog-rgba8+row-filter+deflate-level-9', entries };
  fs.mkdirSync(path.dirname(manifestPath), { recursive: true });
  const tempManifest = `${manifestPath}.tmp`;
  fs.writeFileSync(tempManifest, JSON.stringify(manifest, null, 2) + '\n');
  fs.renameSync(tempManifest, manifestPath);
}
const saved = sourceBytes - outputBytes;
process.stdout.write(`\n${check ? 'Verified' : apply ? 'Optimized' : 'Dry-run'} ${files.length} PNGs: ${sourceBytes.toLocaleString()} -> ${outputBytes.toLocaleString()} bytes; ${saved.toLocaleString()} bytes (${sourceBytes ? (saved / sourceBytes * 100).toFixed(2) : '0.00'}%) ${apply ? `; replaced ${changed}` : ''}\n`);
