/**
 * Minimal, dependency-free ZIP archive writer/reader (PKWARE APPNOTE 6.3.x).
 *
 * Used by the backup tool (backup.ts) to package Shaders/ + Textures/ into
 * `reshade-shaders-vN-yyyymmdd-hhmmss.zip` archives and to restore them. The
 * harness deliberately keeps a zero-npm-dependency runtime (see util.ts), so
 * the subset of ZIP needed here is implemented first-party:
 *
 *  - writer: STORE (method 0) and DEFLATE (method 8, via node:zlib deflateRaw),
 *    per-entry CRC-32, UTF-8 name flag when needed, DOS date/time, central
 *    directory + end-of-central-directory records
 *  - reader: end-of-central-directory scan, central directory walk, inflate,
 *    full CRC-32 and size verification on every entry
 *
 * Everything is verified against Info-ZIP `unzip -t` in the selftest suite on
 * platforms where unzip is installed (external cross-check, honestly skipped
 * and reported when absent).
 */
import * as fs from 'node:fs';
import * as zlib from 'node:zlib';

const LOCAL_HEADER_SIG = 0x04034b50;
const CENTRAL_SIG = 0x02014b50;
const EOCD_SIG = 0x06054b50;
const LOCAL_HEADER_SIZE = 30;
const CENTRAL_SIZE = 46;
const EOCD_SIZE = 22;
/** ZIP version field value: 2.0 (deflate support). */
const VERSION_NEEDED = 20;

// ---------------------------------------------------------------------------
// CRC-32 (IEEE 802.3, reflected, poly 0xEDB88320 — identical to Info-ZIP)

const CRC_TABLE: Uint32Array = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c >>> 0;
  }
  return t;
})();

export function crc32(buf: Buffer): number {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

// ---------------------------------------------------------------------------
// DOS date/time

export function dosDateTime(d: Date): { time: number; date: number } {
  const year = Math.max(1980, d.getFullYear()); // DOS epoch starts at 1980
  const time = (d.getHours() << 11) | (d.getMinutes() << 5) | Math.floor(d.getSeconds() / 2);
  const date = ((year - 1980) << 9) | ((d.getMonth() + 1) << 5) | d.getDate();
  return { time, date };
}

// ---------------------------------------------------------------------------
// Writer

export interface ZipEntryInput {
  /** Archive-internal path with forward slashes (e.g. `Shaders/Group/A.fx`). */
  path: string;
  /** Bytes, or a lazy reader used by the streaming writer to bound memory. */
  data?: Buffer | (() => Buffer);
  /** Absolute source file path; used by the streaming backup writer. */
  sourcePath?: string;
  /** POSIX permission bits (for example 0o755); preserved by backup/restore on Unix. */
  mode?: number;
}

function assertEntryPath(p: string): void {
  if (p.length === 0) throw new Error('zip entry path must not be empty');
  if (p.includes('\\')) throw new Error(`zip entry path must use forward slashes: ${p}`);
  if (p.startsWith('/') || /^[a-zA-Z]:/.test(p)) throw new Error(`zip entry path must be relative: ${p}`);
  const segments = p.split('/');
  if (segments.includes('..') || segments.includes('.')) throw new Error(`unsafe zip entry path: ${p}`);
  // Max 65535 bytes for the name fields.
  if (Buffer.byteLength(p, 'utf8') > 0xffff) throw new Error(`zip entry path too long: ${p}`);
}

function needsUtf8Flag(p: string): boolean {
  for (const ch of p) if (ch.codePointAt(0)! > 0x7f) return true;
  return false;
}

/** Return true for common formats whose payload is already compressed. */
function isAlreadyCompressed(data: Buffer): boolean {
  if (data.length >= 8
    && data[0] === 0x89 && data[1] === 0x50 && data[2] === 0x4e && data[3] === 0x47
    && data[4] === 0x0d && data[5] === 0x0a && data[6] === 0x1a && data[7] === 0x0a) return true; // PNG
  if (data.length >= 3 && data[0] === 0xff && data[1] === 0xd8 && data[2] === 0xff) return true; // JPEG
  if (data.length >= 12 && data.toString('ascii', 0, 4) === 'RIFF' && data.toString('ascii', 8, 12) === 'WEBP') return true;
  if (data.length >= 4 && data[0] === 0x50 && data[1] === 0x4b
    && ((data[2] === 0x03 && data[3] === 0x04) || (data[2] === 0x05 && data[3] === 0x06) || (data[2] === 0x07 && data[3] === 0x08))) return true; // ZIP
  if (data.length >= 2 && data[0] === 0x1f && data[1] === 0x8b) return true; // gzip
  if (data.length >= 6 && data.toString('ascii', 0, 6) === 'BZh') return true; // bzip2
  if (data.length >= 6 && data[0] === 0xfd && data[1] === 0x37 && data[2] === 0x7a && data[3] === 0x58 && data[4] === 0x5a && data[5] === 0x00) return true; // xz
  if (data.length >= 4 && data[0] === 0x28 && data[1] === 0xb5 && data[2] === 0x2f && data[3] === 0xfd) return true; // zstd
  return false;
}

/** Write one entry (local header + data) to the buffer list; returns the central-directory record. */
function writeEntry(entry: ZipEntryInput, dos: { time: number; date: number }, out: Buffer[], central: Buffer[]): number {
  assertEntryPath(entry.path);
  const name = Buffer.from(entry.path, 'utf8');
  const data = typeof entry.data === 'function' ? entry.data() : (entry.data ?? Buffer.alloc(0));
  const crc = crc32(data);
  let method = 0;
  let payload: Buffer = data;
  // PNG/JPEG/WebP and archive/compression formats already contain compressed
  // streams. Skip a futile deflate pass for them; keep the stored bytes intact.
  if (!isAlreadyCompressed(data)) {
    // Level 6 is the size/speed knee for this source tree: sample output was
    // within ~0.2% of level 9 at roughly one-third of its compression time.
    const compressed = zlib.deflateRawSync(data, { level: 6 });
    if (compressed.length < data.length) {
      method = 8;
      payload = compressed;
    }
  }
  const flags = needsUtf8Flag(entry.path) ? 0x0800 : 0;

  const lfh = Buffer.alloc(LOCAL_HEADER_SIZE);
  lfh.writeUInt32LE(LOCAL_HEADER_SIG, 0);
  lfh.writeUInt16LE(VERSION_NEEDED, 4);
  lfh.writeUInt16LE(flags, 6);
  lfh.writeUInt16LE(method, 8);
  lfh.writeUInt16LE(dos.time, 10);
  lfh.writeUInt16LE(dos.date, 12);
  lfh.writeUInt32LE(crc, 14);
  lfh.writeUInt32LE(payload.length, 18);
  lfh.writeUInt32LE(data.length, 22);
  lfh.writeUInt16LE(name.length, 26);
  lfh.writeUInt16LE(0, 28); // extra field length
  out.push(lfh, name, payload);

  const cde = Buffer.alloc(CENTRAL_SIZE);
  cde.writeUInt32LE(CENTRAL_SIG, 0);
  // Mark the archive as Unix-created so extraction tools can honor POSIX mode bits.
  cde.writeUInt16LE((3 << 8) | VERSION_NEEDED, 4);  // Unix, ZIP specification 2.0
  cde.writeUInt16LE(VERSION_NEEDED, 6);  // version needed
  cde.writeUInt16LE(flags, 8);
  cde.writeUInt16LE(method, 10);
  cde.writeUInt16LE(dos.time, 12);
  cde.writeUInt16LE(dos.date, 14);
  cde.writeUInt32LE(crc, 16);
  cde.writeUInt32LE(payload.length, 20);
  cde.writeUInt32LE(data.length, 24);
  cde.writeUInt16LE(name.length, 28);
  cde.writeUInt16LE(0, 30);              // extra length
  cde.writeUInt16LE(0, 32);              // comment length
  cde.writeUInt16LE(0, 34);              // disk number start
  cde.writeUInt16LE(0, 36);              // internal attributes
  // Store regular-file type plus permission bits in the Unix external attributes.
  // Default to ordinary non-executable data files when no mode is supplied.
  const mode = (entry.mode ?? 0o644) & 0o777;
  cde.writeUInt32LE(((0o100000 | mode) << 16) >>> 0, 38);
  cde.writeUInt32LE(0, 42);              // local header offset — patched by caller
  central.push(cde, name);
  return LOCAL_HEADER_SIZE + name.length + payload.length;
}

/** Create an in-memory ZIP archive from the given entries. */
export function zipCreate(entries: ZipEntryInput[], opts: { date?: Date } = {}): Buffer {
  const dos = dosDateTime(opts.date ?? new Date());
  const out: Buffer[] = [];
  const central: Buffer[] = [];
  let offset = 0;
  for (const e of entries) {
    const written = writeEntry(e, dos, out, central);
    // Patch the central record's local-header offset (last CENTRAL_SIZE+n
    // buffer pair belongs to this entry).
    const cde = central[central.length - 2];
    cde.writeUInt32LE(offset, 42);
    offset += written;
  }
  const cdBuf = Buffer.concat(central);
  const eocd = Buffer.alloc(EOCD_SIZE);
  eocd.writeUInt32LE(EOCD_SIG, 0);
  eocd.writeUInt16LE(0, 4);                     // disk number
  eocd.writeUInt16LE(0, 6);                     // disk with central directory
  eocd.writeUInt16LE(entries.length, 8);        // entries on this disk
  eocd.writeUInt16LE(entries.length, 10);       // total entries
  eocd.writeUInt32LE(cdBuf.length, 12);         // central directory size
  eocd.writeUInt32LE(offset, 16);               // central directory offset
  eocd.writeUInt16LE(0, 20);                    // comment length
  return Buffer.concat([...out, cdBuf, eocd]);
}

/**
 * Streaming variant for large trees: appends entries to an already-open file
 * descriptor so the whole archive never has to exist in memory at once. The
 * caller is responsible for opening (and closing) the descriptor.
 *
 * Returns the number of entries written and the total archive size.
 */
export function zipWriteFd(fd: number, entries: Iterable<ZipEntryInput>, opts: { date?: Date } = {}): { count: number; bytes: number } {
  const dos = dosDateTime(opts.date ?? new Date());
  const centralRecords: Buffer[] = [];
  let offset = 0;
  let count = 0;
  const write = (b: Buffer) => {
    fs.writeSync(fd, b);
    offset += b.length;
  };
  for (const e of entries) {
    const out: Buffer[] = [];
    const central: Buffer[] = [];
    writeEntry(e, dos, out, central);
    const cde = central[central.length - 2];
    cde.writeUInt32LE(offset, 42);
    for (const b of out) write(b);
    centralRecords.push(...central);
    count++;
  }
  const cdStart = offset;
  for (const b of centralRecords) write(b);
  const eocd = Buffer.alloc(EOCD_SIZE);
  eocd.writeUInt32LE(EOCD_SIG, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(count, 8);
  eocd.writeUInt16LE(count, 10);
  eocd.writeUInt32LE(offset - cdStart, 12);
  eocd.writeUInt32LE(cdStart, 16);
  eocd.writeUInt16LE(0, 20);
  write(eocd);
  return { count, bytes: offset };
}

// ---------------------------------------------------------------------------
// Reader

export interface ZipEntry {
  path: string;
  data: Buffer;
  method: number;
  crc: number;
  /** POSIX permission bits when the archive records Unix attributes. */
  mode?: number;
}

/**
 * Read a ZIP archive from a buffer, verifying every entry's CRC-32 and sizes.
 * Throws a descriptive error on any structural corruption.
 */
export function zipRead(zip: Buffer): ZipEntry[] {
  if (zip.length < EOCD_SIZE) throw new Error('not a zip archive: file smaller than end-of-central-directory record');
  // Scan backwards for the EOCD signature; the record is correct only when
  // signature position + 22 + commentLength equals the file length.
  let eocd = -1;
  const minStart = Math.max(0, zip.length - (EOCD_SIZE + 0xffff));
  for (let i = zip.length - EOCD_SIZE; i >= minStart; i--) {
    if (zip.readUInt32LE(i) === EOCD_SIG) {
      const commentLen = zip.readUInt16LE(i + 20);
      if (i + EOCD_SIZE + commentLen === zip.length) {
        eocd = i;
        break;
      }
    }
  }
  if (eocd < 0) throw new Error('not a zip archive: end-of-central-directory signature not found');

  const count = zip.readUInt16LE(eocd + 10);
  let off = zip.readUInt32LE(eocd + 16);
  const out: ZipEntry[] = [];
  for (let n = 0; n < count; n++) {
    if (off + CENTRAL_SIZE > zip.length) throw new Error(`corrupt central directory: entry ${n + 1} out of bounds`);
    if (zip.readUInt32LE(off) !== CENTRAL_SIG) throw new Error(`corrupt central directory: bad signature at offset ${off}`);
    const madeBy = zip.readUInt16LE(off + 4);
    const creatorSystem = madeBy >>> 8;
    const externalAttributes = zip.readUInt32LE(off + 38);
    const unixMode = (externalAttributes >>> 16) & 0xffff;
    const mode = creatorSystem === 3 && (unixMode & 0o170000) === 0o100000
      ? unixMode & 0o777
      : undefined;
    const method = zip.readUInt16LE(off + 10);
    const crc = zip.readUInt32LE(off + 16);
    const csize = zip.readUInt32LE(off + 20);
    const usize = zip.readUInt32LE(off + 24);
    const nameLen = zip.readUInt16LE(off + 28);
    const extraLen = zip.readUInt16LE(off + 30);
    const commentLen = zip.readUInt16LE(off + 32);
    const localOff = zip.readUInt32LE(off + 42);
    const name = zip.subarray(off + CENTRAL_SIZE, off + CENTRAL_SIZE + nameLen).toString('utf8');

    if (localOff + LOCAL_HEADER_SIZE > zip.length || zip.readUInt32LE(localOff) !== LOCAL_HEADER_SIG) {
      throw new Error(`corrupt local header for entry '${name}'`);
    }
    const lNameLen = zip.readUInt16LE(localOff + 26);
    const lExtraLen = zip.readUInt16LE(localOff + 28);
    const dataStart = localOff + LOCAL_HEADER_SIZE + lNameLen + lExtraLen;
    let data = zip.subarray(dataStart, dataStart + csize);
    if (method === 8) {
      try {
        data = zlib.inflateRawSync(data);
      } catch (err) {
        throw new Error(`corrupt deflate stream for entry '${name}': ${(err as Error).message}`);
      }
    } else if (method !== 0) {
      throw new Error(`unsupported compression method ${method} for entry '${name}'`);
    }
    if (data.length !== usize) throw new Error(`size mismatch for entry '${name}': expected ${usize} bytes, got ${data.length}`);
    if (crc32(data) !== crc) throw new Error(`CRC-32 mismatch for entry '${name}': archive is corrupt`);
    out.push({ path: name, data: Buffer.from(data), method, crc, ...(mode === undefined ? {} : { mode }) });
    off += CENTRAL_SIZE + nameLen + extraLen + commentLen;
  }
  return out;
}
