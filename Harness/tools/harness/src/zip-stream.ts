/**
 * File-streaming ZIP64 writer and extractor used by production backups.
 *
 * The small in-memory zipCreate/zipRead helpers remain in zip.ts for unit
 * tests and small synthetic payloads. This module handles real backup files:
 * one input file and one temporary compressed spool are resident at a time;
 * central-directory records are spooled to disk; ZIP64 fields are emitted
 * when a file, archive offset, central directory, or entry count exceeds the
 * classic ZIP limits. Compression is lossless and a DEFLATE trial is kept
 * only when it is smaller than the original payload.
 */
import * as fs from 'node:fs';
import * as fsp from 'node:fs/promises';
import * as os from 'node:os';
import * as path from 'node:path';
import { Readable, Transform } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { constants as zlibConstants, createDeflateRaw, createInflateRaw } from 'node:zlib';
import type { ZipEntryInput } from './zip.ts';

const LOCAL = 0x04034b50;
const CENTRAL = 0x02014b50;
const EOCD = 0x06054b50;
const ZIP64_EOCD = 0x06064b50;
const ZIP64_LOCATOR = 0x07064b50;
const ZIP64_EXTRA = 0x0001;
const U32_MAX = 0xffff_ffff;
const U16_MAX = 0xffff;
const HEADER_LOCAL = 30;
const HEADER_CENTRAL = 46;
const DESCRIPTOR_SIGNATURE = 0x08074b50;

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let bit = 0; bit < 8; bit++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    table[i] = c >>> 0;
  }
  return table;
})();

function crcUpdate(crc: number, chunk: Buffer): number {
  let value = crc;
  for (let i = 0; i < chunk.length; i++) value = CRC_TABLE[(value ^ chunk[i]) & 0xff] ^ (value >>> 8);
  return value >>> 0;
}

function finishCrc(crc: number): number { return (crc ^ 0xffff_ffff) >>> 0; }

function safeNumber(value: bigint, label: string): number {
  if (value < 0n || value > BigInt(Number.MAX_SAFE_INTEGER)) {
    throw new Error(`${label} exceeds the safe file-offset range supported by this runtime`);
  }
  return Number(value);
}

function dosDateTime(date: Date): { time: number; date: number } {
  const year = Math.max(1980, date.getFullYear());
  return {
    time: (date.getHours() << 11) | (date.getMinutes() << 5) | Math.floor(date.getSeconds() / 2),
    date: ((year - 1980) << 9) | ((date.getMonth() + 1) << 5) | date.getDate(),
  };
}

function validatePath(name: string): void {
  if (!name || name.includes('\\') || name.startsWith('/') || /^[A-Za-z]:/.test(name)) {
    throw new Error(`unsafe ZIP entry path: ${name}`);
  }
  const parts = name.split('/');
  if (parts.some((part) => part === '.' || part === '..' || part === '')) {
    throw new Error(`unsafe ZIP entry path: ${name}`);
  }
  if (Buffer.byteLength(name, 'utf8') > U16_MAX) throw new Error(`ZIP entry name is too long: ${name}`);
}

function alreadyCompressedByName(name: string): boolean {
  // EchelonFX .pak files are mixed containers: individual payloads are either
  // DEFLATE or raw. Trial ZIP compression can still shrink package metadata
  // and raw PNG entries, so .pak is intentionally not in this skip list.
  return /\.(?:jpe?g|webp|avif|zip|gz|xz|zst|bz2|7z|rar|mp3|mp4|m4a|ogg|opus|woff2|pdf)$/i.test(name);
}

function zip64Extra(values: bigint[]): Buffer {
  const body = Buffer.alloc(values.length * 8);
  values.forEach((value, index) => body.writeBigUInt64LE(value, index * 8));
  const extra = Buffer.alloc(4 + body.length);
  extra.writeUInt16LE(ZIP64_EXTRA, 0);
  extra.writeUInt16LE(body.length, 2);
  body.copy(extra, 4);
  return extra;
}

async function writeAt(handle: fsp.FileHandle, buffer: Buffer, position: bigint): Promise<void> {
  let offset = 0;
  let pos = safeNumber(position, 'archive position');
  while (offset < buffer.length) {
    const result = await handle.write(buffer, offset, buffer.length - offset, pos);
    if (result.bytesWritten <= 0) throw new Error('short write while creating ZIP archive');
    offset += result.bytesWritten;
    pos += result.bytesWritten;
  }
}

async function copyFileAt(source: string, target: fsp.FileHandle, position: bigint): Promise<bigint> {
  let cursor = position;
  const stream = fs.createReadStream(source, { highWaterMark: 256 * 1024 });
  for await (const item of stream) {
    const chunk = Buffer.isBuffer(item) ? item : Buffer.from(item);
    await writeAt(target, chunk, cursor);
    cursor += BigInt(chunk.length);
  }
  return cursor - position;
}

interface PayloadResult {
  spool: string;
  method: number;
  crc: number;
  compressedSize: bigint;
  uncompressedSize: bigint;
}

async function spoolPayload(entry: ZipEntryInput, tempDir: string, index: number, compressionLevel: number): Promise<PayloadResult> {
  if (!entry.sourcePath && entry.data === undefined) throw new Error(`ZIP entry ${entry.path} has no source`);
  const buffer = entry.sourcePath ? undefined : (typeof entry.data === 'function' ? entry.data() : entry.data);
  const source = (): Readable => entry.sourcePath
    ? fs.createReadStream(entry.sourcePath, { highWaterMark: 256 * 1024 })
    : Readable.from([buffer ?? Buffer.alloc(0)]);
  const tryDeflate = !alreadyCompressedByName(entry.path);
  const prefix = path.join(tempDir, `payload-${index}`);
  const storedPath = `${prefix}.store`;
  let crcState = 0xffff_ffff;
  let uncompressedSize = 0n;
  const checksum = new Transform({
    transform(chunk: Buffer, _encoding, callback) {
      crcState = crcUpdate(crcState, chunk);
      uncompressedSize += BigInt(chunk.length);
      callback(null, chunk);
    },
  });

  if (tryDeflate) {
    // Numeric .cube LUTs can benefit from zlib's filtered-data strategy. Trial
    // both strategies and keep the smaller stream per file; no LUT bytes are
    // transformed, only losslessly compressed with a different DEFLATE mode.
    const strategies = /\.cube$/i.test(entry.path)
      ? [zlibConstants.Z_DEFAULT_STRATEGY, zlibConstants.Z_FILTERED]
      : [zlibConstants.Z_DEFAULT_STRATEGY];
    let bestPath: string | null = null;
    let bestSize: bigint | null = null;
    for (let strategyIndex = 0; strategyIndex < strategies.length; strategyIndex++) {
      const candidatePath = `${prefix}.deflate-${strategyIndex}`;
      const stream = source();
      await pipeline(
        stream,
        strategyIndex === 0 ? checksum : new Transform({ transform(chunk, _encoding, callback) { callback(null, chunk); } }),
        createDeflateRaw({ level: compressionLevel, strategy: strategies[strategyIndex] }),
        fs.createWriteStream(candidatePath),
      );
      const candidateSize = BigInt((await fsp.stat(candidatePath)).size);
      if (bestSize === null || candidateSize < bestSize) {
        if (bestPath) await fsp.rm(bestPath, { force: true });
        bestPath = candidatePath;
        bestSize = candidateSize;
      } else {
        await fsp.rm(candidatePath, { force: true });
      }
    }
    if (bestPath && bestSize !== null && bestSize < uncompressedSize) {
      return { spool: bestPath, method: 8, crc: finishCrc(crcState), compressedSize: bestSize, uncompressedSize };
    }
    if (bestPath) await fsp.rm(bestPath, { force: true });
  } else {
    await pipeline(source(), checksum, fs.createWriteStream(storedPath));
    return {
      spool: storedPath,
      method: 0,
      crc: finishCrc(crcState),
      compressedSize: BigInt((await fsp.stat(storedPath)).size),
      uncompressedSize,
    };
  }

  // A non-compressible candidate is re-read into a STORE spool. Both passes
  // are streamed, and the first pass has already computed the CRC and size.
  await pipeline(source(), fs.createWriteStream(storedPath));
  return {
    spool: storedPath,
    method: 0,
    crc: finishCrc(crcState),
    compressedSize: BigInt((await fsp.stat(storedPath)).size),
    uncompressedSize,
  };
}

export interface StreamingZipResult { count: number; bytes: number; storedBytes: number; deflatedBytes: number; }

/** Create a ZIP/ZIP64 archive without buffering source files or the central directory. */
export async function zipWriteFileStreaming(
  archivePath: string,
  entries: Iterable<ZipEntryInput>,
  options: { date?: Date; compressionLevel?: number; forceZip64?: boolean } = {},
): Promise<StreamingZipResult> {
  const tempDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'reshade-zip-'));
  const centralPath = path.join(tempDir, 'central-directory.bin');
  const archiveHandle = await fsp.open(archivePath, 'w');
  const centralHandle = await fsp.open(centralPath, 'w');
  const dos = dosDateTime(options.date ?? new Date());
  let position = 0n;
  let centralBytes = 0n;
  let count = 0;
  let storedBytes = 0;
  let deflatedBytes = 0;
  let zip64Archive = options.forceZip64 === true;
  try {
    for (const entry of entries) {
      validatePath(entry.path);
      const name = Buffer.from(entry.path, 'utf8');
      const payload = await spoolPayload(entry, tempDir, count, Math.max(0, Math.min(9, Math.trunc(options.compressionLevel ?? 9))));
      const localOffset = position;
      const size64 = payload.uncompressedSize > BigInt(U32_MAX) || payload.compressedSize > BigInt(U32_MAX);
      const localExtra = size64 ? zip64Extra([payload.uncompressedSize, payload.compressedSize]) : Buffer.alloc(0);
      const local = Buffer.alloc(HEADER_LOCAL);
      local.writeUInt32LE(LOCAL, 0);
      local.writeUInt16LE(size64 ? 45 : 20, 4);
      local.writeUInt16LE(Buffer.byteLength(entry.path, 'utf8') > 0 ? 0x0800 : 0, 6);
      local.writeUInt16LE(payload.method, 8);
      local.writeUInt16LE(dos.time, 10);
      local.writeUInt16LE(dos.date, 12);
      local.writeUInt32LE(payload.crc, 14);
      local.writeUInt32LE(size64 ? U32_MAX : Number(payload.compressedSize), 18);
      local.writeUInt32LE(size64 ? U32_MAX : Number(payload.uncompressedSize), 22);
      local.writeUInt16LE(name.length, 26);
      local.writeUInt16LE(localExtra.length, 28);
      await writeAt(archiveHandle, local, position); position += BigInt(local.length);
      await writeAt(archiveHandle, name, position); position += BigInt(name.length);
      if (localExtra.length) { await writeAt(archiveHandle, localExtra, position); position += BigInt(localExtra.length); }
      const copied = await copyFileAt(payload.spool, archiveHandle, position);
      if (copied !== payload.compressedSize) throw new Error(`short payload spool for ${entry.path}`);
      position += copied;
      await fsp.rm(payload.spool, { force: true });

      const offset64 = localOffset > BigInt(U32_MAX);
      const centralZip64Values: bigint[] = [];
      if (payload.uncompressedSize > BigInt(U32_MAX)) centralZip64Values.push(payload.uncompressedSize);
      if (payload.compressedSize > BigInt(U32_MAX)) centralZip64Values.push(payload.compressedSize);
      if (offset64) centralZip64Values.push(localOffset);
      const centralExtra = centralZip64Values.length ? zip64Extra(centralZip64Values) : Buffer.alloc(0);
      const cde = Buffer.alloc(HEADER_CENTRAL);
      cde.writeUInt32LE(CENTRAL, 0);
      cde.writeUInt16LE((3 << 8) | (centralZip64Values.length ? 45 : 20), 4);
      cde.writeUInt16LE(size64 || offset64 ? 45 : 20, 6);
      cde.writeUInt16LE(0x0800, 8);
      cde.writeUInt16LE(payload.method, 10);
      cde.writeUInt16LE(dos.time, 12);
      cde.writeUInt16LE(dos.date, 14);
      cde.writeUInt32LE(payload.crc, 16);
      cde.writeUInt32LE(payload.compressedSize > BigInt(U32_MAX) ? U32_MAX : Number(payload.compressedSize), 20);
      cde.writeUInt32LE(payload.uncompressedSize > BigInt(U32_MAX) ? U32_MAX : Number(payload.uncompressedSize), 24);
      cde.writeUInt16LE(name.length, 28);
      cde.writeUInt16LE(centralExtra.length, 30);
      cde.writeUInt16LE(0, 32);
      cde.writeUInt16LE(0, 34);
      cde.writeUInt16LE(0, 36);
      const mode = (entry.mode ?? 0o644) & 0o777;
      cde.writeUInt32LE(((0o100000 | mode) << 16) >>> 0, 38);
      cde.writeUInt32LE(offset64 ? U32_MAX : Number(localOffset), 42);
      await writeAt(centralHandle, cde, centralBytes); centralBytes += BigInt(cde.length);
      await writeAt(centralHandle, name, centralBytes); centralBytes += BigInt(name.length);
      if (centralExtra.length) { await writeAt(centralHandle, centralExtra, centralBytes); centralBytes += BigInt(centralExtra.length); }

      if (payload.method === 8) deflatedBytes += Number(payload.uncompressedSize);
      else storedBytes += Number(payload.uncompressedSize);
      if (size64 || offset64) zip64Archive = true;
      count++;
    }

    const centralStart = position;
    const copiedCentral = await copyFileAt(centralPath, archiveHandle, position);
    if (copiedCentral !== centralBytes) throw new Error('central directory spool size mismatch');
    position += copiedCentral;
    const needsZip64End = zip64Archive || count >= U16_MAX || centralBytes > BigInt(U32_MAX) || centralStart > BigInt(U32_MAX);
    if (needsZip64End) {
      const zip64Offset = position;
      const record = Buffer.alloc(56);
      record.writeUInt32LE(ZIP64_EOCD, 0);
      record.writeBigUInt64LE(44n, 4);
      record.writeUInt16LE((3 << 8) | 45, 12);
      record.writeUInt16LE(45, 14);
      record.writeUInt32LE(0, 16);
      record.writeUInt32LE(0, 20);
      record.writeBigUInt64LE(BigInt(count), 24);
      record.writeBigUInt64LE(BigInt(count), 32);
      record.writeBigUInt64LE(centralBytes, 40);
      record.writeBigUInt64LE(centralStart, 48);
      await writeAt(archiveHandle, record, position); position += BigInt(record.length);
      const locator = Buffer.alloc(20);
      locator.writeUInt32LE(ZIP64_LOCATOR, 0);
      locator.writeUInt32LE(0, 4);
      locator.writeBigUInt64LE(zip64Offset, 8);
      locator.writeUInt32LE(1, 16);
      await writeAt(archiveHandle, locator, position); position += BigInt(locator.length);
    }
    const end = Buffer.alloc(22);
    end.writeUInt32LE(EOCD, 0);
    end.writeUInt16LE(0, 4);
    end.writeUInt16LE(0, 6);
    end.writeUInt16LE(needsZip64End ? U16_MAX : count, 8);
    end.writeUInt16LE(needsZip64End ? U16_MAX : count, 10);
    end.writeUInt32LE(needsZip64End ? U32_MAX : Number(centralBytes), 12);
    end.writeUInt32LE(needsZip64End ? U32_MAX : Number(centralStart), 16);
    end.writeUInt16LE(0, 20);
    await writeAt(archiveHandle, end, position); position += BigInt(end.length);
    await archiveHandle.sync();
    return { count, bytes: safeNumber(position, 'archive size'), storedBytes, deflatedBytes };
  } finally {
    await centralHandle.close().catch(() => undefined);
    await archiveHandle.close().catch(() => undefined);
    await fsp.rm(tempDir, { recursive: true, force: true });
  }
}

async function readAt(handle: fsp.FileHandle, length: number, position: number): Promise<Buffer> {
  const buffer = Buffer.alloc(length);
  let offset = 0;
  while (offset < length) {
    const result = await handle.read(buffer, offset, length - offset, position + offset);
    if (result.bytesRead === 0) throw new Error('unexpected end of ZIP archive');
    offset += result.bytesRead;
  }
  return buffer;
}

function parseZip64Values(extra: Buffer, needs: { usize: boolean; csize: boolean; offset: boolean }): { usize?: bigint; csize?: bigint; offset?: bigint } {
  let at = 0;
  while (at + 4 <= extra.length) {
    const id = extra.readUInt16LE(at);
    const size = extra.readUInt16LE(at + 2);
    const start = at + 4;
    const end = start + size;
    if (end > extra.length) throw new Error('malformed ZIP extra field');
    if (id === ZIP64_EXTRA) {
      let cursor = start;
      const result: { usize?: bigint; csize?: bigint; offset?: bigint } = {};
      const take = (key: 'usize' | 'csize' | 'offset') => {
        if (cursor + 8 > end) throw new Error('truncated ZIP64 extra field');
        result[key] = extra.readBigUInt64LE(cursor);
        cursor += 8;
      };
      if (needs.usize) take('usize');
      if (needs.csize) take('csize');
      if (needs.offset) take('offset');
      return result;
    }
    at = end;
  }
  if (needs.usize || needs.csize || needs.offset) throw new Error('ZIP64 field missing from extra data');
  return {};
}

interface ZipEnd { count: bigint; centralOffset: number; centralSize: number; }

async function locateCentralDirectory(handle: fsp.FileHandle, fileSize: number): Promise<ZipEnd> {
  const tailLength = Math.min(fileSize, 22 + 0xffff + 20 + 56);
  const tailStart = fileSize - tailLength;
  const tail = await readAt(handle, tailLength, tailStart);
  let eocdRel = -1;
  for (let i = tail.length - 22; i >= 0; i--) {
    if (tail.readUInt32LE(i) !== EOCD) continue;
    if (i + 22 + tail.readUInt16LE(i + 20) === tail.length) { eocdRel = i; break; }
  }
  if (eocdRel < 0) throw new Error('ZIP end-of-central-directory record not found');
  const eocdAbs = tailStart + eocdRel;
  const total16 = tail.readUInt16LE(eocdRel + 10);
  const size32 = tail.readUInt32LE(eocdRel + 12);
  const off32 = tail.readUInt32LE(eocdRel + 16);
  if (total16 !== U16_MAX && size32 !== U32_MAX && off32 !== U32_MAX) {
    return { count: BigInt(total16), centralOffset: off32, centralSize: size32 };
  }
  if (eocdAbs < 20) throw new Error('ZIP64 locator missing');
  const locator = await readAt(handle, 20, eocdAbs - 20);
  if (locator.readUInt32LE(0) !== ZIP64_LOCATOR) throw new Error('ZIP64 locator signature missing');
  const zip64Offset = safeNumber(locator.readBigUInt64LE(8), 'ZIP64 directory offset');
  const record = await readAt(handle, 56, zip64Offset);
  if (record.readUInt32LE(0) !== ZIP64_EOCD) throw new Error('ZIP64 end record signature missing');
  return {
    count: record.readBigUInt64LE(32),
    centralSize: safeNumber(record.readBigUInt64LE(40), 'central directory size'),
    centralOffset: safeNumber(record.readBigUInt64LE(48), 'central directory offset'),
  };
}

export interface ZipFileEntry {
  path: string;
  method: number;
  crc: number;
  compressedSize: number;
  uncompressedSize: number;
  localOffset: number;
  dataOffset: number;
  mode?: number;
}

/** Iterate central-directory metadata without loading the archive or entry payloads. */
export async function* zipIterFileEntries(archivePath: string): AsyncGenerator<ZipFileEntry> {
  const handle = await fsp.open(archivePath, 'r');
  try {
    const fileSize = (await handle.stat()).size;
    const end = await locateCentralDirectory(handle, fileSize);
    let offset = end.centralOffset;
    if (end.centralOffset < 0 || end.centralSize < 0 || end.centralOffset > fileSize - end.centralSize) throw new Error('ZIP central directory extends beyond archive bounds');
    const centralEnd = end.centralOffset + end.centralSize;
    for (let n = 0n; n < end.count; n++) {
      if (offset + HEADER_CENTRAL > centralEnd) throw new Error(`central-directory entry ${n + 1n} out of bounds`);
      const head = await readAt(handle, HEADER_CENTRAL, offset);
      if (head.readUInt32LE(0) !== CENTRAL) throw new Error(`bad central-directory signature at ${offset}`);
      const madeBy = head.readUInt16LE(4);
      const flags = head.readUInt16LE(8);
      const method = head.readUInt16LE(10);
      const crc = head.readUInt32LE(16);
      const c32 = head.readUInt32LE(20);
      const u32 = head.readUInt32LE(24);
      const nameLength = head.readUInt16LE(28);
      const extraLength = head.readUInt16LE(30);
      const commentLength = head.readUInt16LE(32);
      const offset32 = head.readUInt32LE(42);
      const variableLength = nameLength + extraLength + commentLength;
      const variable = await readAt(handle, variableLength, offset + HEADER_CENTRAL);
      const name = variable.subarray(0, nameLength).toString('utf8');
      validatePath(name);
      const extra = variable.subarray(nameLength, nameLength + extraLength);
      if (flags & 1) throw new Error(`encrypted ZIP entry is not supported: ${name}`);
      if (method !== 0 && method !== 8) throw new Error(`unsupported compression method ${method} for '${name}'`);
      const zip64 = parseZip64Values(extra, { usize: u32 === U32_MAX, csize: c32 === U32_MAX, offset: offset32 === U32_MAX });
      const usize = zip64.usize ?? BigInt(u32);
      const csize = zip64.csize ?? BigInt(c32);
      const localOffset = zip64.offset ?? BigInt(offset32);
      const local = await readAt(handle, HEADER_LOCAL, safeNumber(localOffset, 'local header offset'));
      if (local.readUInt32LE(0) !== LOCAL) throw new Error(`invalid local header for '${name}'`);
      const localFlags = local.readUInt16LE(6);
      const localMethod = local.readUInt16LE(8);
      if (localFlags !== flags || localMethod !== method) throw new Error(`local/central flags or method mismatch for '${name}'`);
      if (flags & 8) throw new Error(`data-descriptor ZIP entry is unsupported: ${name}`);
      const localNameLength = local.readUInt16LE(26);
      const localExtraLength = local.readUInt16LE(28);
      const localNameExtra = await readAt(handle, localNameLength + localExtraLength, safeNumber(localOffset, 'local header offset') + HEADER_LOCAL);
      const localName = localNameExtra.subarray(0, localNameLength).toString('utf8');
      if (localName !== name) throw new Error(`local/central filename mismatch for '${name}'`);
      if (local.readUInt32LE(14) !== crc) throw new Error(`local/central CRC mismatch for '${name}'`);
      const localCompressed32 = local.readUInt32LE(18);
      const localUncompressed32 = local.readUInt32LE(22);
      const dataOffset = safeNumber(localOffset, 'local header offset') + HEADER_LOCAL + localNameLength + localExtraLength;
      const compressedSize = safeNumber(csize, 'compressed entry size');
      const uncompressedSize = safeNumber(usize, 'uncompressed entry size');
      if (localCompressed32 !== U32_MAX && localCompressed32 !== compressedSize) throw new Error(`local/central compressed size mismatch for '${name}'`);
      if (localUncompressed32 !== U32_MAX && localUncompressed32 !== uncompressedSize) throw new Error(`local/central uncompressed size mismatch for '${name}'`);
      if (dataOffset > end.centralOffset || compressedSize > end.centralOffset - dataOffset) throw new Error(`entry payload overlaps central directory: ${name}`);
      const ext = head.readUInt32LE(38);
      const rawMode = (ext >>> 16) & 0xffff;
      const mode = (madeBy >>> 8) === 3 && (rawMode & 0o170000) === 0o100000 ? rawMode & 0o777 : undefined;
      yield { path: name, method, crc, compressedSize, uncompressedSize, localOffset: safeNumber(localOffset, 'local header offset'), dataOffset, ...(mode === undefined ? {} : { mode }) };
      offset += HEADER_CENTRAL + variableLength;
    }
    if (offset !== centralEnd) throw new Error('central-directory size/count mismatch');
  } finally {
    await handle.close();
  }
}

/** Extract one entry with streaming CRC/size validation and atomic destination replacement. */
export async function zipExtractFile(archivePath: string, entry: ZipFileEntry, destination: string): Promise<void> {
  await fsp.mkdir(path.dirname(destination), { recursive: true });
  const tempPath = `${destination}.restore-${process.pid}-${Math.random().toString(36).slice(2, 8)}`;
  let crcState = 0xffff_ffff;
  let size = 0;
  const verifier = new Transform({
    transform(chunk: Buffer, _encoding, callback) {
      crcState = crcUpdate(crcState, chunk);
      size += chunk.length;
      callback(null, chunk);
    },
    flush(callback) {
      const crc = finishCrc(crcState);
      if (size !== entry.uncompressedSize) callback(new Error(`size mismatch for '${entry.path}': expected ${entry.uncompressedSize}, got ${size}`));
      else if (crc !== entry.crc) callback(new Error(`CRC mismatch for '${entry.path}'`));
      else callback();
    },
  });
  try {
    const source: Readable = entry.compressedSize === 0
      ? Readable.from([])
      : fs.createReadStream(archivePath, {
        start: entry.dataOffset,
        end: entry.dataOffset + entry.compressedSize - 1,
        highWaterMark: 256 * 1024,
      });
    const destinationStream = fs.createWriteStream(tempPath, { flags: 'wx' });
    if (entry.method === 8) await pipeline(source, createInflateRaw(), verifier, destinationStream);
    else await pipeline(source, verifier, destinationStream);
    await fsp.rename(tempPath, destination);
    if (process.platform !== 'win32' && entry.mode !== undefined) await fsp.chmod(destination, entry.mode);
  } catch (error) {
    await fsp.rm(tempPath, { force: true }).catch(() => undefined);
    throw error;
  }
}
