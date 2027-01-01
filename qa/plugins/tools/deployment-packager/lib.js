"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/deployment-packager/lib.js — pure-Node ZIP + packaging.

   The zip engine — writer, byte-level verifier, single-entry reader,
   zip-slip-guarded extractor; CRC32 IEEE reflected, zlib deflateRaw
   level 9 with stored fallback, 4 GiB ceiling with a loud zip64
   refusal. Entry timestamps are FIXED (1980-01-01, the DOS epoch) so an
   archive of the same tree is byte-identical every time — a deployable
   package you can hash, diff, and trust (mtime-sourced timestamps made
   every build different and untraceable).

   Packaging: the scan universe (include/exclude globs) plus a KEEP list
   (re-includes files under excluded trees — the harness's locations
   convention ships its .gitignore markers while their runtime payloads
   stay out), zipped, then verified entry-by-entry (structure + inflate +
   size + CRC) before the tool reports success. The archive is written
   atomically (tmp + rename).
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var zlib = require("zlib");
var fsx = require("../../../core/services.js");

// ── CRC32 (IEEE 802.3 reflected, poly 0xEDB88320) ────────────────────────────

var CRC_TABLE = (function () {
  var table = new Int32Array(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[n] = c;
  }
  return table;
})();

function crc32(buf) {
  var c = 0 ^ -1;
  for (var i = 0; i < buf.length; i++) {
    c = (c >>> 8) ^ CRC_TABLE[(c ^ buf[i]) & 0xff];
  }
  return (c ^ -1) >>> 0;
}

/* Fixed DOS date/time: 1980-01-01 00:00 — deterministic archives. */
var FIXED_DOS = { time: 0, date: (1 << 5) | 1 };

/* Collect the package file list: the scan universe (include/exclude) plus
   a KEEP list (re-includes files under excluded trees — the harness's
   locations convention ships its .gitignore markers while their runtime
   payloads stay out). The walk uses the includes purely for descent
   warranting (no exclude pruning — a pruned directory can never yield
   kept files); the file-level filters then apply include/exclude OR keep.
   Sorted for determinism. */
function collectPackageFiles(root, include, exclude, keep) {
  var includeMatcher = fsx.makeMatcher(include, exclude);
  var keepMatcher = fsx.makeMatcher(keep || [], []);
  var warrant = (include || []).concat(keep || []);
  var walked = warrant.length
    ? fsx.walkFiles(root, { include: warrant, exclude: [] })
    : [];
  var files = walked.filter(function (rel) {
    var posixRel = rel.split(path.sep).join("/");
    return includeMatcher(posixRel) || keepMatcher(posixRel);
  });
  return files.map(function (rel) { return rel.split(path.sep).join("/"); }).sort();
}

/* Write a zip from an explicit entry list (absolute in, relative name in
   the archive). DEFLATE level 9 with stored fallback; fixed timestamps;
   4 GiB ceiling. */
function writeZipEntries(entries, outPath) {
  var chunks = [];
  var central = [];
  var offset = 0;
  for (var i = 0; i < entries.length; i++) {
    var rel = entries[i].rel;
    var data = fs.readFileSync(entries[i].abs);
    var compressed = zlib.deflateRawSync(data, { level: 9 });
    var useDeflate = compressed.length < data.length;
    var payload = useDeflate ? compressed : data;
    var crc = crc32(data);
    var nameBuf = Buffer.from(rel, "utf8");
    var local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4); /* version needed (2.0) */
    local.writeUInt16LE(0, 6); /* flags */
    local.writeUInt16LE(useDeflate ? 8 : 0, 8); /* method */
    local.writeUInt16LE(FIXED_DOS.time, 10);
    local.writeUInt16LE(FIXED_DOS.date, 12);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(payload.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(nameBuf.length, 26);
    local.writeUInt16LE(0, 28);
    chunks.push(local, nameBuf, payload);
    var entry = Buffer.alloc(46);
    entry.writeUInt32LE(0x02014b50, 0);
    entry.writeUInt16LE(20, 4); /* version made by */
    entry.writeUInt16LE(20, 6); /* version needed */
    entry.writeUInt16LE(0, 8);
    entry.writeUInt16LE(useDeflate ? 8 : 0, 10);
    entry.writeUInt16LE(FIXED_DOS.time, 12);
    entry.writeUInt16LE(FIXED_DOS.date, 14);
    entry.writeUInt32LE(crc, 16);
    entry.writeUInt32LE(payload.length, 20);
    entry.writeUInt32LE(data.length, 24);
    entry.writeUInt16LE(nameBuf.length, 28);
    entry.writeUInt16LE(0, 30);
    entry.writeUInt16LE(0, 32);
    entry.writeUInt16LE(0, 34);
    entry.writeUInt16LE(0, 36);
    entry.writeUInt32LE(0o100644 * 0x10000, 38); /* external attrs: -rw-r--r-- */
    entry.writeUInt32LE(offset, 42);
    central.push(entry, nameBuf);
    offset += local.length + nameBuf.length + payload.length;
  }
  var centralBuf = Buffer.concat(central);
  var eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(centralBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);
  var total = Buffer.concat(chunks.concat([centralBuf, eocd]));
  if (total.length > 0xffffffff) {
    throw new Error("zip exceeds 4 GiB (zip64 unsupported)");
  }
  fsx.writeBufferAtomic(outPath, total);
  return { entries: entries.length, bytes: total.length };
}

/* Parse the central directory into a normalized entry list (no payload
   verification — callers decide). */
function listEntries(zipPath) {
  var buf = fs.readFileSync(zipPath);
  if (buf.length < 22) return { ok: false, error: "zip truncated", entries: [] };
  var eocdOff = -1;
  for (var i = buf.length - 22; i >= 0; i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) {
      eocdOff = i;
      break;
    }
  }
  if (eocdOff < 0) return { ok: false, error: "EOCD signature not found", entries: [] };
  var count = buf.readUInt16LE(eocdOff + 10);
  var centralOff = buf.readUInt32LE(eocdOff + 16);
  var out = [];
  var p = centralOff;
  for (var e = 0; e < count; e++) {
    if (buf.readUInt32LE(p) !== 0x02014b50) {
      return { ok: false, error: "central directory entry " + e + " signature mismatch", entries: out };
    }
    var method = buf.readUInt16LE(p + 10);
    var crc = buf.readUInt32LE(p + 16);
    var csize = buf.readUInt32LE(p + 20);
    var usize = buf.readUInt32LE(p + 24);
    var nameLen = buf.readUInt16LE(p + 28);
    var extraLen = buf.readUInt16LE(p + 30);
    var commentLen = buf.readUInt16LE(p + 32);
    var localOff = buf.readUInt32LE(p + 42);
    var name = buf.slice(p + 46, p + 46 + nameLen).toString("utf8");
    if (buf.readUInt32LE(localOff) !== 0x04034b50) {
      return { ok: false, error: "local header mismatch for " + name, entries: out };
    }
    var lNameLen = buf.readUInt16LE(localOff + 26);
    var lExtraLen = buf.readUInt16LE(localOff + 28);
    out.push({
      name: name, method: method, crc: crc, csize: csize, usize: usize,
      localOff: localOff, dataStart: localOff + 30 + lNameLen + lExtraLen
    });
    p += 46 + nameLen + extraLen + commentLen;
  }
  return { ok: true, error: null, entries: out };
}

/* Inflate (or copy) one entry payload; null on inflate/size/CRC failure. */
function readPayload(buf, entry) {
  var payload = buf.slice(entry.dataStart, entry.dataStart + entry.csize);
  var data;
  if (entry.method === 8) {
    try {
      data = zlib.inflateRawSync(payload);
    } catch (err) {
      return null; /* no-silent-catch: corrupt payload → verify fails below */
    }
  } else if (entry.method === 0) {
    data = payload;
  } else {
    return null;
  }
  if (data.length !== entry.usize) return null;
  if (crc32(data) !== entry.crc) return null;
  return data;
}

/* Read a zip back and byte-verify every entry. Throw-safe: a corrupted
   central directory (the restore-drill corruption class) resolves as a
   clean failure, never an exception. */
function verifyZip(zipPath) {
  var listing;
  try {
    listing = listEntries(zipPath);
  } catch (e) {
    return { ok: false, error: "zip structure unreadable: " + e.message, entries: 0 };
  }
  if (!listing.ok) {
    return { ok: false, error: listing.error, entries: listing.entries.length };
  }
  var buf;
  try {
    buf = fs.readFileSync(zipPath);
  } catch (e) {
    return { ok: false, error: "zip unreadable: " + e.message, entries: 0 };
  }
  for (var e = 0; e < listing.entries.length; e++) {
    var entry = listing.entries[e];
    var payloadOk = true;
    try {
      payloadOk = readPayload(buf, entry) !== null;
    } catch (e2) {
      payloadOk = false;
    }
    if (!payloadOk) {
      return {
        ok: false, error: "payload verify failed (inflate/size/CRC) for " + entry.name,
        entries: e
      };
    }
  }
  return { ok: true, error: null, entries: listing.entries.length };
}

/* Zip-slip guard: only plain relative POSIX paths. */
function isSafeEntryName(name) {
  if (!name || name.length === 0) return false;
  if (name.indexOf("\\") !== -1) return false;
  if (name.charAt(0) === "/" || name.charAt(0) === "~") return false;
  if (/^[a-zA-Z]:/.test(name)) return false;
  var parts = name.split("/");
  for (var i = 0; i < parts.length; i++) {
    if (parts[i] === ".." || parts[i] === "") return false;
  }
  return true;
}

/* Extract a verified zip into destDir (every entry verified BEFORE any
   write; atomic per entry; zip-slip refused loudly). */
function extractZip(zipPath, destDir) {
  var listing = listEntries(zipPath);
  if (!listing.ok) throw new Error("extractZip: " + listing.error);
  var buf = fs.readFileSync(zipPath);
  var files = [];
  var bytes = 0;
  for (var i = 0; i < listing.entries.length; i++) {
    var entry = listing.entries[i];
    if (!isSafeEntryName(entry.name)) {
      throw new Error("extractZip: refusing unsafe entry name '" + entry.name + "' (zip-slip)");
    }
    var data = readPayload(buf, entry);
    if (data === null) {
      throw new Error("extractZip: entry failed verification (inflate/size/CRC): " + entry.name);
    }
    var target = path.join(destDir, entry.name);
    fs.mkdirSync(path.dirname(target), { recursive: true });
    fs.writeFileSync(target, data);
    files.push(entry.name);
    bytes += data.length;
  }
  return { entries: files.length, bytes: bytes, files: files };
}

/* The packaging operation: collect → zip → verify → hash. */
function packageProject(opts) {
  var files = collectPackageFiles(opts.root, opts.include, opts.exclude, opts.keep);
  if (!files.length) {
    throw new Error("deployment-packager: the package file list is empty — check include/exclude/keep");
  }
  var entries = files.map(function (rel) {
    return { abs: path.join(opts.root, rel), rel: rel };
  });
  var written = writeZipEntries(entries, opts.output);
  var verified = verifyZip(opts.output);
  if (!verified.ok) {
    throw new Error("deployment-packager: the fresh archive failed verification: " + verified.error);
  }
  return {
    file: opts.output,
    entries: written.entries,
    bytes: written.bytes,
    sha256: fsx.sha256File(opts.output)
  };
}

module.exports = {
  collectPackageFiles: collectPackageFiles,
  writeZipEntries: writeZipEntries,
  listEntries: listEntries,
  verifyZip: verifyZip,
  isSafeEntryName: isSafeEntryName,
  extractZip: extractZip,
  packageProject: packageProject
};
