/**
 * Image decoding/encoding with zero dependencies (node:zlib only).
 *
 * Supported:
 *  - PNG decode: bit depths 1/2/4/8/16, color types 0 (gray), 2 (rgb),
 *    3 (palette), 4 (gray+alpha), 6 (rgba). Non-interlaced only (interlaced
 *    PNGs are rejected with a clear error -- documented limitation).
 *  - PNG encode: 8-bit RGB/RGBA, filter 0.
 *  - BMP decode: 24/32 bpp uncompressed (BI_RGB), bottom-up and top-down.
 *  - TGA decode: type 2 (uncompressed) and 10 (RLE), 24/32 bpp.
 *  - JPEG / DDS: header probes only (dimensions), for texture validation.
 *
 * All decoders return RGBA with values normalized to [0,1].
 */
import * as zlib from 'node:zlib';

export interface DecodedImage {
  width: number;
  height: number;
  /** RGBA8, row-major, normalized to [0,1], length = width*height*4. */
  data: Float32Array;
  sourceFormat: string;
}

// ---------------------------------------------------------------- PNG decode

function paeth(a: number, b: number, c: number): number {
  const p = a + b - c;
  const pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
  if (pa <= pb && pa <= pc) return a;
  if (pb <= pc) return b;
  return c;
}

export function decodePng(buf: Buffer): DecodedImage {
  const SIG = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
  if (buf.length < 8 || !buf.subarray(0, 8).equals(SIG)) throw new Error('not a PNG file');
  let pos = 8;
  let width = 0, height = 0, bitDepth = 0, colorType = 0, interlace = 0;
  let palette: Buffer | null = null;
  let trns: Buffer | null = null;
  const idat: Buffer[] = [];
  while (pos + 8 <= buf.length) {
    const length = buf.readUInt32BE(pos);
    const type = buf.toString('ascii', pos + 4, pos + 8);
    const data = buf.subarray(pos + 8, pos + 8 + length);
    switch (type) {
      case 'IHDR':
        width = data.readUInt32BE(0);
        height = data.readUInt32BE(4);
        bitDepth = data[8];
        colorType = data[9];
        interlace = data[12];
        break;
      case 'PLTE':
        palette = data;
        break;
      case 'tRNS':
        trns = data;
        break;
      case 'IDAT':
        idat.push(data);
        break;
      case 'IEND':
        pos = buf.length;
        continue;
    }
    pos += 12 + length;
  }
  if (width <= 0 || height <= 0) throw new Error('invalid PNG dimensions');
  if (interlace !== 0) throw new Error(`interlaced PNG is not supported by the harness image decoder (bitDepth=${bitDepth}, colorType=${colorType})`);
  if (idat.length === 0) throw new Error('PNG has no image data');

  const raw = zlib.inflateSync(Buffer.concat(idat));
  const channels = colorType === 0 ? 1 : colorType === 2 ? 3 : colorType === 3 ? 1 : colorType === 4 ? 2 : 4;
  const bitsPerRow = width * channels * bitDepth;
  const bytesPerRow = Math.ceil(bitsPerRow / 8);
  const bpp = Math.max(1, Math.floor((channels * bitDepth) / 8)); // filter unit
  const stride = bytesPerRow + 1;

  // Un-filter scanlines.
  const out = Buffer.alloc(bytesPerRow * height);
  for (let y = 0; y < height; y++) {
    const f = raw[y * stride];
    const rowStart = y * bytesPerRow;
    const prevStart = rowStart - bytesPerRow;
    for (let x = 0; x < bytesPerRow; x++) {
      const idx = y * stride + 1 + x;
      const v = raw[idx];
      const a = x >= bpp ? out[rowStart + x - bpp] : 0;
      const b = y > 0 ? out[prevStart + x] : 0;
      const c = x >= bpp && y > 0 ? out[prevStart + x - bpp] : 0;
      switch (f) {
        case 0: out[rowStart + x] = v; break;
        case 1: out[rowStart + x] = (v + a) & 0xff; break;
        case 2: out[rowStart + x] = (v + b) & 0xff; break;
        case 3: out[rowStart + x] = (v + ((a + b) >> 1)) & 0xff; break;
        case 4: out[rowStart + x] = (v + paeth(a, b, c)) & 0xff; break;
        default: throw new Error(`unknown PNG filter ${f}`);
      }
    }
  }

  // Expand to RGBA floats.
  const data = new Float32Array(width * height * 4);
  const maxVal = (1 << bitDepth) - 1;
  const readSample = (row: number, col: number, ch: number): number => {
    const bitPos = (col * channels + ch) * bitDepth;
    const byte = out[row * bytesPerRow + Math.floor(bitPos / 8)];
    const shift = 8 - (bitPos % 8) - bitDepth;
    const mask = (1 << bitDepth) - 1;
    if (bitDepth >= 8) {
      // multi-byte samples (16)
      const byteIdx = row * bytesPerRow + Math.floor(bitPos / 8);
      if (bitDepth === 16) return out.readUInt16BE(byteIdx);
      return out[byteIdx];
    }
    return (byte >> shift) & mask;
  };

  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const o = (y * width + x) * 4;
      switch (colorType) {
        case 0: {
          const g = readSample(y, x, 0) / maxVal;
          data[o] = g; data[o + 1] = g; data[o + 2] = g; data[o + 3] = 1;
          break;
        }
        case 2: {
          data[o] = readSample(y, x, 0) / maxVal;
          data[o + 1] = readSample(y, x, 1) / maxVal;
          data[o + 2] = readSample(y, x, 2) / maxVal;
          data[o + 3] = 1;
          break;
        }
        case 3: {
          if (!palette) throw new Error('palette PNG without PLTE chunk');
          const pi = readSample(y, x, 0);
          data[o] = palette[pi * 3] / 255;
          data[o + 1] = palette[pi * 3 + 1] / 255;
          data[o + 2] = palette[pi * 3 + 2] / 255;
          data[o + 3] = trns && pi < trns.length ? trns[pi] / 255 : 1;
          break;
        }
        case 4: {
          const g = readSample(y, x, 0) / maxVal;
          data[o] = g; data[o + 1] = g; data[o + 2] = g;
          data[o + 3] = readSample(y, x, 1) / maxVal;
          break;
        }
        case 6: {
          data[o] = readSample(y, x, 0) / maxVal;
          data[o + 1] = readSample(y, x, 1) / maxVal;
          data[o + 2] = readSample(y, x, 2) / maxVal;
          data[o + 3] = readSample(y, x, 3) / maxVal;
          break;
        }
        default:
          throw new Error(`unsupported PNG color type ${colorType}`);
      }
    }
  }
  return { width, height, data, sourceFormat: `png(c${colorType},d${bitDepth})` };
}

// ---------------------------------------------------------------- PNG encode

function crc32(buf: Buffer): number {
  let c = ~0;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xEDB88320 & -(c & 1));
  }
  return ~c >>> 0;
}

function chunk(type: string, data: Buffer): Buffer {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const typeBuf = Buffer.from(type, 'ascii');
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(Buffer.concat([typeBuf, data])), 0);
  return Buffer.concat([len, typeBuf, data, crc]);
}

/** Encode 8-bit RGB or RGBA (values 0-255) as a non-interlaced PNG. */
export function encodePng(width: number, height: number, rgbaOrRgb: Uint8Array, channels: 3 | 4 = 4): Buffer {
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = channels === 4 ? 6 : 2;
  ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = 0;
  const stride = width * channels;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y++) {
    raw[y * (stride + 1)] = 0; // filter none
    Buffer.from(rgbaOrRgb.subarray(y * stride, (y + 1) * stride)).copy(raw, y * (stride + 1) + 1);
  }
  const compressed = zlib.deflateSync(raw, { level: 9 });
  return Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    chunk('IHDR', ihdr),
    chunk('IDAT', compressed),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}

// ---------------------------------------------------------------- BMP decode

export function decodeBmp(buf: Buffer): DecodedImage {
  if (buf.length < 54 || buf[0] !== 0x42 || buf[1] !== 0x4d) throw new Error('not a BMP file');
  const dataOffset = buf.readUInt32LE(10);
  const dibSize = buf.readUInt32LE(14);
  const width = buf.readInt32LE(18);
  let height = buf.readInt32LE(22);
  const topDown = height < 0;
  height = Math.abs(height);
  const bpp = buf.readUInt16LE(28);
  const compression = buf.readUInt32LE(30);
  if (compression !== 0) throw new Error(`unsupported BMP compression ${compression}`);
  if (bpp !== 24 && bpp !== 32) throw new Error(`unsupported BMP bit depth ${bpp}`);
  const bytesPerPixel = bpp / 8;
  const rowSize = Math.floor((bpp * width + 31) / 32) * 4;
  const data = new Float32Array(width * height * 4);
  for (let y = 0; y < height; y++) {
    const srcY = topDown ? y : height - 1 - y;
    for (let x = 0; x < width; x++) {
      const p = dataOffset + srcY * rowSize + x * bytesPerPixel;
      const o = (y * width + x) * 4;
      data[o] = buf[p + 2] / 255;
      data[o + 1] = buf[p + 1] / 255;
      data[o + 2] = buf[p] / 255;
      data[o + 3] = bpp === 32 ? buf[p + 3] / 255 : 1;
    }
  }
  return { width, height, data, sourceFormat: `bmp${bpp}` };
}

// ---------------------------------------------------------------- TGA decode

export function decodeTga(buf: Buffer): DecodedImage {
  if (buf.length < 18) throw new Error('not a TGA file');
  const idLength = buf[0];
  const cmapType = buf[1];
  const imageType = buf[2];
  const width = buf.readUInt16LE(12);
  const height = buf.readUInt16LE(14);
  const bpp = buf[16];
  const descriptor = buf[17];
  const topDown = (descriptor & 0x20) !== 0;
  if (cmapType !== 0) throw new Error('colormapped TGA not supported');
  if (imageType !== 2 && imageType !== 10) throw new Error(`unsupported TGA image type ${imageType}`);
  if (bpp !== 24 && bpp !== 32) throw new Error(`unsupported TGA bit depth ${bpp}`);
  const bytesPerPixel = bpp / 8;
  let pos = 18 + idLength;
  const pixels = Buffer.alloc(width * height * bytesPerPixel);
  if (imageType === 2) {
    pixels.set(buf.subarray(pos, pos + pixels.length));
  } else {
    // RLE
    let o = 0;
    while (o < pixels.length) {
      const packet = buf[pos++];
      const count = (packet & 0x7f) + 1;
      if (packet & 0x80) {
        const pixel = buf.subarray(pos, pos + bytesPerPixel);
        pos += bytesPerPixel;
        for (let i = 0; i < count && o < pixels.length; i++) {
          pixel.copy(pixels, o);
          o += bytesPerPixel;
        }
      } else {
        const len = count * bytesPerPixel;
        buf.copy(pixels, o, pos, pos + len);
        pos += len;
        o += len;
      }
    }
  }
  const data = new Float32Array(width * height * 4);
  for (let y = 0; y < height; y++) {
    const srcY = topDown ? y : height - 1 - y;
    for (let x = 0; x < width; x++) {
      const p = (srcY * width + x) * bytesPerPixel;
      const o = (y * width + x) * 4;
      data[o] = pixels[p + 2] / 255;
      data[o + 1] = pixels[p + 1] / 255;
      data[o + 2] = pixels[p] / 255;
      data[o + 3] = bpp === 32 ? pixels[p + 3] / 255 : 1;
    }
  }
  return { width, height, data, sourceFormat: `tga${bpp}${imageType === 10 ? '-rle' : ''}` };
}

/** Encode 8-bit BGR(A) as an uncompressed bottom-up BMP (BI_RGB). */
export function encodeBmp(width: number, height: number, rgba: Uint8Array, channels: 3 | 4 = 4): Buffer {
  const bytesPerPixel = channels;
  const rowSize = Math.floor((bytesPerPixel * 8 * width + 31) / 32) * 4;
  const dataSize = rowSize * height;
  const buf = Buffer.alloc(54 + dataSize);
  buf[0] = 0x42; buf[1] = 0x4d;
  buf.writeUInt32LE(54 + dataSize, 2);
  buf.writeUInt32LE(54, 10); // data offset
  buf.writeUInt32LE(40, 14); // DIB header size
  buf.writeInt32LE(width, 18);
  buf.writeInt32LE(height, 22);
  buf.writeUInt16LE(1, 26);
  buf.writeUInt16LE(bytesPerPixel * 8, 28);
  buf.writeUInt32LE(0, 30); // BI_RGB
  buf.writeUInt32LE(dataSize, 34);
  for (let y = 0; y < height; y++) {
    const srcY = height - 1 - y; // bottom-up
    for (let x = 0; x < width; x++) {
      const src = (srcY * width + x) * 4; // input is always RGBA
      const dst = 54 + y * rowSize + x * bytesPerPixel;
      buf[dst] = rgba[src + 2];
      buf[dst + 1] = rgba[src + 1];
      buf[dst + 2] = rgba[src];
      if (channels === 4) buf[dst + 3] = rgba[src + 3];
    }
  }
  return buf;
}

/** Encode 8-bit BGR(A) as an uncompressed bottom-up TGA (type 2). */
export function encodeTga(width: number, height: number, rgba: Uint8Array, channels: 3 | 4 = 4): Buffer {
  const header = Buffer.alloc(18);
  header[2] = 2; // uncompressed true-color
  header.writeUInt16LE(width, 12);
  header.writeUInt16LE(height, 14);
  header[16] = channels * 8;
  header[17] = channels === 4 ? 8 : 0; // attribute bits (alpha), bottom-up origin
  const out = Buffer.alloc(width * height * channels);
  for (let y = 0; y < height; y++) {
    const srcY = height - 1 - y; // bottom-up
    for (let x = 0; x < width; x++) {
      const src = (srcY * width + x) * 4;
      const dst = (y * width + x) * channels;
      out[dst] = rgba[src + 2];
      out[dst + 1] = rgba[src + 1];
      out[dst + 2] = rgba[src];
      if (channels === 4) out[dst + 3] = rgba[src + 3];
    }
  }
  return Buffer.concat([header, out]);
}

// ------------------------------------------------------- header probes

export function probeJpegDims(buf: Buffer): [number, number] | null {
  if (buf.length < 4 || buf[0] !== 0xff || buf[1] !== 0xd8) return null;
  let pos = 2;
  while (pos + 4 <= buf.length) {
    if (buf[pos] !== 0xff) { pos++; continue; }
    const marker = buf[pos + 1];
    if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
      return [buf.readUInt16BE(pos + 7), buf.readUInt16BE(pos + 5)];
    }
    const len = buf.readUInt16BE(pos + 2);
    pos += 2 + len;
  }
  return null;
}

export function probeDdsDims(buf: Buffer): [number, number] | null {
  if (buf.length < 20 || buf.toString('ascii', 0, 4) !== 'DDS ') return null;
  return [buf.readUInt32LE(12), buf.readUInt32LE(16)];
}

/** Decode any supported image format; throws with a clear message otherwise. */
export function decodeImage(buf: Buffer, filename: string): DecodedImage {
  const lower = filename.toLowerCase();
  if (lower.endsWith('.png')) return decodePng(buf);
  if (lower.endsWith('.bmp')) return decodeBmp(buf);
  if (lower.endsWith('.tga')) return decodeTga(buf);
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
    const dims = probeJpegDims(buf);
    if (dims) throw new Error('JPEG pixel decoding is not supported by the harness (dimensions only); convert captures to PNG/BMP for visual comparison');
    throw new Error('invalid JPEG file');
  }
  if (lower.endsWith('.dds')) {
    const dims = probeDdsDims(buf);
    if (dims) throw new Error('DDS pixel decoding is not supported by the harness (dimensions only); convert captures to PNG/BMP for visual comparison');
    throw new Error('invalid DDS file');
  }
  throw new Error(`unsupported image format: ${filename}`);
}

/** Header-level dimension probe for any format (returns null when unknown). */
export function probeImageDims(buf: Buffer, filename: string): [number, number] | null {
  const lower = filename.toLowerCase();
  try {
    if (lower.endsWith('.png')) {
      if (buf.length >= 24 && buf[12] === 0x49) return [buf.readUInt32BE(16), buf.readUInt32BE(20)];
      return null;
    }
    if (lower.endsWith('.bmp')) return [Math.abs(buf.readInt32LE(18)), Math.abs(buf.readInt32LE(22))];
    if (lower.endsWith('.tga')) return [buf.readUInt16LE(12), buf.readUInt16LE(14)];
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return probeJpegDims(buf);
    if (lower.endsWith('.dds')) return probeDdsDims(buf);
  } catch {
    return null;
  }
  return null;
}
