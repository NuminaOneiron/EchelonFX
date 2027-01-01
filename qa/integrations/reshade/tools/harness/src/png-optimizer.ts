/**
 * Lossless PNG recompression for the shipped EchelonFX texture set.
 *
 * Only the IDAT zlib stream is rewritten. IHDR and every ancillary chunk are
 * retained byte-for-byte, so color profiles, gamma/chromaticity, palette and
 * transparency metadata cannot be silently dropped or normalized.
 *
 * Deliberately conservative scope: non-interlaced, 8-bit PNG color types 0, 2,
 * 3, 4 and 6. Other valid PNG variants are returned unchanged with a reason.
 */
import * as zlib from 'node:zlib';
import { createHash } from 'node:crypto';

const PNG_SIGNATURE = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
const PNG_COLOR_CHANNELS: Readonly<Record<number, number>> = { 0: 1, 2: 3, 3: 1, 4: 2, 6: 4 };

interface PngChunk {
  type: string;
  data: Buffer;
  encoded: Buffer;
  start: number;
  end: number;
}

export interface PngOptimizationResult {
  data: Buffer;
  changed: boolean;
  reason: string;
  width?: number;
  height?: number;
  bitDepth?: number;
  colorType?: number;
  hasAlpha?: boolean;
  originalBytes: number;
  optimizedBytes: number;
  pixelSha256?: string;
  metadataSha256?: string;
  idatOriginalBytes?: number;
  idatOptimizedBytes?: number;
}

function crc32(data: Buffer): number {
  let crc = 0xffffffff;
  for (let i = 0; i < data.length; i++) {
    crc ^= data[i];
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (0xedb88320 & -(crc & 1));
  }
  return (~crc) >>> 0;
}

function paeth(a: number, b: number, c: number): number {
  const p = a + b - c;
  const pa = Math.abs(p - a);
  const pb = Math.abs(p - b);
  const pc = Math.abs(p - c);
  return pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
}

function decodeRows(filtered: Buffer, width: number, height: number, bpp: number): Buffer {
  const stride = width * bpp;
  const expected = height * (stride + 1);
  if (filtered.length !== expected) throw new Error(`PNG scanline size mismatch (${filtered.length} != ${expected})`);
  const pixels = Buffer.allocUnsafe(height * stride);
  for (let y = 0; y < height; y++) {
    const sourceRow = y * (stride + 1) + 1;
    const targetRow = y * stride;
    const previousRow = targetRow - stride;
    const filter = filtered[sourceRow - 1];
    if (filter > 4) throw new Error(`unsupported PNG filter ${filter}`);
    for (let x = 0; x < stride; x++) {
      const raw = filtered[sourceRow + x];
      const left = x >= bpp ? pixels[targetRow + x - bpp] : 0;
      const up = y > 0 ? pixels[previousRow + x] : 0;
      const upLeft = y > 0 && x >= bpp ? pixels[previousRow + x - bpp] : 0;
      let predictor = 0;
      switch (filter) {
        case 1: predictor = left; break;
        case 2: predictor = up; break;
        case 3: predictor = (left + up) >>> 1; break;
        case 4: predictor = paeth(left, up, upLeft); break;
      }
      pixels[targetRow + x] = (raw + predictor) & 0xff;
    }
  }
  return pixels;
}

function filterRows(pixels: Buffer, width: number, height: number, bpp: number): Buffer {
  const stride = width * bpp;
  const output = Buffer.allocUnsafe(height * (stride + 1));
  const previousOffset = (y: number): number => (y - 1) * stride;
  for (let y = 0; y < height; y++) {
    const rowOffset = y * stride;
    const priorOffset = y > 0 ? previousOffset(y) : -1;
    const filteredOffset = y * (stride + 1);
    const scores = [0, 0, 0, 0, 0];
    const current = pixels;

    // Score all five PNG filters with the standard signed-byte magnitude
    // heuristic, sampling the row (about 128 positions on wide textures).
    // Materialize only the winning filtered row in the full-row second pass.
    // PNG filters are reversible; this heuristic changes compression ratio,
    // never decoded samples. A full-row second pass writes the selected filter.
    const samplePixelStep = Math.max(1, Math.floor(width / 128));
    for (let pixel = 0; pixel < width; pixel += samplePixelStep) {
      const firstByte = pixel * bpp;
      for (let channel = 0; channel < bpp; channel++) {
        const x = firstByte + channel;
        const value = current[rowOffset + x];
        const left = x >= bpp ? current[rowOffset + x - bpp] : 0;
        const up = priorOffset >= 0 ? current[priorOffset + x] : 0;
        const upLeft = priorOffset >= 0 && x >= bpp ? current[priorOffset + x - bpp] : 0;
        const p0 = value;
        const p1 = (value - left) & 0xff;
        const p2 = (value - up) & 0xff;
        const p3 = (value - ((left + up) >>> 1)) & 0xff;
        const p4 = (value - paeth(left, up, upLeft)) & 0xff;
        scores[0] += p0 < 128 ? p0 : 256 - p0;
        scores[1] += p1 < 128 ? p1 : 256 - p1;
        scores[2] += p2 < 128 ? p2 : 256 - p2;
        scores[3] += p3 < 128 ? p3 : 256 - p3;
        scores[4] += p4 < 128 ? p4 : 256 - p4;
      }
    }

    let bestFilter = 0;
    for (let filter = 1; filter < 5; filter++) if (scores[filter] < scores[bestFilter]) bestFilter = filter;
    output[filteredOffset] = bestFilter;
    for (let x = 0; x < stride; x++) {
      const value = current[rowOffset + x];
      const left = x >= bpp ? current[rowOffset + x - bpp] : 0;
      const up = priorOffset >= 0 ? current[priorOffset + x] : 0;
      const upLeft = priorOffset >= 0 && x >= bpp ? current[priorOffset + x - bpp] : 0;
      let predictor = 0;
      switch (bestFilter) {
        case 1: predictor = left; break;
        case 2: predictor = up; break;
        case 3: predictor = (left + up) >>> 1; break;
        case 4: predictor = paeth(left, up, upLeft); break;
      }
      output[filteredOffset + 1 + x] = (value - predictor) & 0xff;
    }
  }
  return output;
}

function parseChunks(input: Buffer): { chunks: PngChunk[]; width: number; height: number; bitDepth: number; colorType: number; idatBytes: Buffer } {
  if (input.length < PNG_SIGNATURE.length || !input.subarray(0, 8).equals(PNG_SIGNATURE)) throw new Error('not a PNG');
  const chunks: PngChunk[] = [];
  const idatParts: Buffer[] = [];
  let width = 0, height = 0, bitDepth = -1, colorType = -1, sawIend = false, sawIdat = false, idatEnded = false;
  let offset = 8;
  while (offset < input.length) {
    if (offset + 12 > input.length) throw new Error('truncated PNG chunk header');
    const length = input.readUInt32BE(offset);
    const end = offset + 12 + length;
    if (end > input.length) throw new Error('truncated PNG chunk payload');
    const type = input.toString('ascii', offset + 4, offset + 8);
    const data = input.subarray(offset + 8, offset + 8 + length);
    const expectedCrc = input.readUInt32BE(offset + 8 + length);
    const typeAndData = input.subarray(offset + 4, offset + 8 + length);
    if (crc32(typeAndData) !== expectedCrc) throw new Error(`PNG CRC mismatch in ${type}`);
    const chunk: PngChunk = { type, data, encoded: input.subarray(offset, end), start: offset, end };
    chunks.push(chunk);
    if (type === 'IHDR') {
      if (length !== 13 || chunks.length !== 1) throw new Error('invalid PNG IHDR');
      width = data.readUInt32BE(0);
      height = data.readUInt32BE(4);
      bitDepth = data[8];
      colorType = data[9];
      if (data[10] !== 0 || data[11] !== 0) throw new Error('unsupported PNG compression/filter method');
      if (data[12] !== 0) throw new Error('interlaced PNG is outside optimizer scope');
    } else if (type === 'IDAT') {
      if (idatEnded) throw new Error('non-consecutive PNG IDAT chunks');
      sawIdat = true;
      idatParts.push(data);
    } else {
      if (sawIdat) idatEnded = true;
      if (type === 'IEND') {
        if (length !== 0 || end !== input.length) throw new Error('invalid PNG IEND/trailing data');
        sawIend = true;
        break;
      }
      // APNG is not an ordinary still-image texture; leave it untouched.
      if (type === 'acTL' || type === 'fcTL' || type === 'fdAT') throw new Error('animated PNG is outside optimizer scope');
    }
    offset = end;
  }
  if (!sawIend || !sawIdat || width <= 0 || height <= 0) throw new Error('incomplete PNG structure');
  if (!PNG_COLOR_CHANNELS[colorType]) throw new Error(`unsupported PNG color type ${colorType}`);
  return { chunks, width, height, bitDepth, colorType, idatBytes: Buffer.concat(idatParts) };
}

function makeIdatChunk(compressed: Buffer): Buffer {
  const type = Buffer.from('IDAT', 'ascii');
  const chunk = Buffer.allocUnsafe(12 + compressed.length);
  chunk.writeUInt32BE(compressed.length, 0);
  type.copy(chunk, 4);
  compressed.copy(chunk, 8);
  chunk.writeUInt32BE(crc32(chunk.subarray(4, 8 + compressed.length)), 8 + compressed.length);
  return chunk;
}

function hash(data: Buffer): string { return createHash('sha256').update(data).digest('hex'); }

/**
 * PNG chunks that describe the encoded samples' color space or HDR display
 * interpretation. Keep their original encoded bytes (including CRC) when a
 * resize tool reconstructs the image stream and drops ancillary chunks.
 * pHYs/eXIf/text chunks are intentionally excluded: they are not color-space
 * definitions and may no longer describe the resized output.
 */
const PNG_COLOR_METADATA_TYPES = new Set(['iCCP', 'sRGB', 'gAMA', 'cHRM', 'cICP', 'mDCv', 'cLLi']);

function scanPngChunks(input: Buffer): PngChunk[] {
  if (input.length < PNG_SIGNATURE.length || !input.subarray(0, 8).equals(PNG_SIGNATURE)) throw new Error('not a PNG');
  const chunks: PngChunk[] = [];
  let offset = 8;
  let sawIhdr = false;
  let sawIend = false;
  while (offset < input.length) {
    if (offset + 12 > input.length) throw new Error('truncated PNG chunk header');
    const length = input.readUInt32BE(offset);
    const end = offset + 12 + length;
    if (end > input.length) throw new Error('truncated PNG chunk payload');
    const type = input.toString('ascii', offset + 4, offset + 8);
    const data = input.subarray(offset + 8, offset + 8 + length);
    const expectedCrc = input.readUInt32BE(offset + 8 + length);
    if (crc32(input.subarray(offset + 4, offset + 8 + length)) !== expectedCrc) throw new Error(`PNG CRC mismatch in ${type}`);
    if (!sawIhdr) {
      if (type !== 'IHDR' || length !== 13) throw new Error('PNG must begin with a 13-byte IHDR');
      sawIhdr = true;
    } else if (type === 'IHDR') {
      throw new Error('duplicate PNG IHDR');
    }
    const chunk: PngChunk = { type, data, encoded: input.subarray(offset, end), start: offset, end };
    chunks.push(chunk);
    offset = end;
    if (type === 'IEND') {
      if (length !== 0 || offset !== input.length) throw new Error('invalid PNG IEND or trailing data');
      sawIend = true;
      break;
    }
  }
  if (!sawIhdr || !sawIend) throw new Error('incomplete PNG structure');
  return chunks;
}

/** Extract supported color-space chunks as their exact encoded PNG bytes. */
export function extractPngColorMetadata(input: Buffer): Buffer[] {
  return scanPngChunks(input)
    .filter((chunk) => PNG_COLOR_METADATA_TYPES.has(chunk.type))
    .map((chunk) => Buffer.from(chunk.encoded));
}

export interface PngColorMetadataRestoreResult {
  data: Buffer;
  changed: boolean;
  restoredTypes: string[];
}

/**
 * Restore source color-space chunks after the native resizer has emitted a
 * fresh PNG. Existing output color chunks are replaced, not duplicated. The
 * original chunk order and bytes are retained; all pixel-bearing IDAT data is
 * untouched. This does not invent a profile when the source had none.
 */
export function restorePngColorMetadata(
  resizedPng: Buffer,
  sourceMetadataChunks: readonly Buffer[],
): PngColorMetadataRestoreResult {
  const outputChunks = scanPngChunks(resizedPng);
  const metadata = sourceMetadataChunks.map((encoded) => {
    if (encoded.length < 12) throw new Error('invalid saved PNG color metadata chunk');
    const length = encoded.readUInt32BE(0);
    if (length + 12 !== encoded.length) throw new Error('invalid saved PNG color metadata chunk length');
    const type = encoded.toString('ascii', 4, 8);
    if (!PNG_COLOR_METADATA_TYPES.has(type)) throw new Error(`unsupported saved PNG color metadata chunk ${type}`);
    if (crc32(encoded.subarray(4, 8 + length)) !== encoded.readUInt32BE(8 + length)) throw new Error(`saved PNG color metadata CRC mismatch in ${type}`);
    return { type, encoded: Buffer.from(encoded) };
  });
  const metadataBytes = Buffer.concat(metadata.map((entry) => entry.encoded));
  const currentBytes = Buffer.concat(outputChunks.filter((chunk) => PNG_COLOR_METADATA_TYPES.has(chunk.type)).map((chunk) => chunk.encoded));
  if (metadataBytes.equals(currentBytes)) {
    return { data: resizedPng, changed: false, restoredTypes: metadata.map((entry) => entry.type) };
  }
  const rebuilt: Buffer[] = [PNG_SIGNATURE];
  for (const chunk of outputChunks) {
    if (PNG_COLOR_METADATA_TYPES.has(chunk.type)) continue;
    rebuilt.push(chunk.encoded);
    if (chunk.type === 'IHDR') for (const entry of metadata) rebuilt.push(entry.encoded);
  }
  const data = Buffer.concat(rebuilt);
  const verified = scanPngChunks(data);
  const verifiedMetadata = Buffer.concat(verified.filter((chunk) => PNG_COLOR_METADATA_TYPES.has(chunk.type)).map((chunk) => chunk.encoded));
  if (!verifiedMetadata.equals(metadataBytes)) throw new Error('restored PNG color metadata does not match source');
  return { data, changed: true, restoredTypes: metadata.map((entry) => entry.type) };
}


/**
 * Recompress a PNG while preserving its exact decoded sample bytes and every
 * non-IDAT chunk. The smallest of several zlib strategies wins; files that do
 * not shrink, or are outside the supported subset, are returned unchanged.
 */
export function optimizePngLosslessly(input: Buffer): PngOptimizationResult {
  const unchanged = (reason: string, metadata?: Partial<PngOptimizationResult>): PngOptimizationResult => ({
    data: input, changed: false, reason, originalBytes: input.length, optimizedBytes: input.length, ...metadata,
  });
  try {
    const parsed = parseChunks(input);
    const { chunks, width, height, bitDepth, colorType, idatBytes } = parsed;
    const channels = PNG_COLOR_CHANNELS[colorType];
    if (bitDepth !== 8) return unchanged(`bit depth ${bitDepth} not in optimizer scope`, { width, height, bitDepth, colorType });
    const bpp = channels;
    const inflated = zlib.inflateSync(idatBytes, { maxOutputLength: height * (width * bpp + 1) });
    const pixels = decodeRows(inflated, width, height, bpp);
    const filtered = filterRows(pixels, width, height, bpp);

    const strategies = [
      zlib.constants.Z_DEFAULT_STRATEGY,
      zlib.constants.Z_FILTERED,
      zlib.constants.Z_RLE,
    ];
    let best = idatBytes;
    for (const strategy of strategies) {
      const candidate = zlib.deflateSync(filtered, { level: 9, strategy, memLevel: 9 });
      if (candidate.length < best.length) best = candidate;
    }
    const pixelSha256 = hash(pixels);
    const nonIdat = Buffer.concat(chunks.filter((c) => c.type !== 'IDAT').map((c) => c.encoded));
    const metadataSha256 = hash(nonIdat);
    if (best.length >= idatBytes.length) {
      return unchanged('lossless re-encode did not reduce IDAT size', {
        width, height, bitDepth, colorType, hasAlpha: colorType === 4 || colorType === 6 || chunks.some((chunk) => chunk.type === 'tRNS'),
        pixelSha256, metadataSha256, idatOriginalBytes: idatBytes.length, idatOptimizedBytes: idatBytes.length,
      });
    }

    const rebuilt: Buffer[] = [PNG_SIGNATURE];
    let inserted = false;
    for (const chunk of chunks) {
      if (chunk.type === 'IDAT') {
        if (!inserted) { rebuilt.push(makeIdatChunk(best)); inserted = true; }
      } else rebuilt.push(chunk.encoded);
    }
    const output = Buffer.concat(rebuilt);

    // Verify newly compressed bytes before returning them to a caller.
    const verified = parseChunks(output);
    const decodedAgain = decodeRows(zlib.inflateSync(verified.idatBytes), width, height, bpp);
    if (!decodedAgain.equals(pixels)) throw new Error('optimized PNG sample bytes differ from source');
    const metadataAgain = Buffer.concat(verified.chunks.filter((c) => c.type !== 'IDAT').map((c) => c.encoded));
    if (!metadataAgain.equals(nonIdat)) throw new Error('optimized PNG metadata chunks differ from source');
    return {
      data: output, changed: true, reason: 'lossless row-filter and DEFLATE optimization',
      width, height, bitDepth, colorType, hasAlpha: colorType === 4 || colorType === 6 || chunks.some((chunk) => chunk.type === 'tRNS'),
      originalBytes: input.length, optimizedBytes: output.length, pixelSha256, metadataSha256,
      idatOriginalBytes: idatBytes.length, idatOptimizedBytes: best.length,
    };
  } catch (error) {
    return unchanged(`left unchanged: ${error instanceof Error ? error.message : String(error)}`);
  }
}
