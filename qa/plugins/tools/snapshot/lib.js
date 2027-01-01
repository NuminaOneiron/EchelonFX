"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/snapshot/lib.js — system snapshot core.

   A snapshot is a manifest of {path, bytes, sha256} for every file in the
   configured scope plus a canonical digest (the tree identity at a moment).
   Semantics:

   - deterministic: sorted walks, canonical digest lines, atomic writes;
   - names are run-stamped with numeric collision suffixes (-2, -3, ...) and
     ALWAYS sorted by (stamp, numeric suffix) — readdir insertion order can
     never decide which snapshot is "newest" (a real flake class, fixed
     once and pinned here by construction);
   - the cap is enforced AFTER a successful write (a failed write never
     evicts history);
   - division of labor: snapshots record WHAT changed WHEN; backup holds
     the bytes for restore.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var crypto = require("crypto");
var fsx = require("../../../core/services.js");

var NAME_RE = /^(\d{8}-\d{6})(?:-(\d+))?\.json$/;

function capture(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var entries = [];
  var bytes = 0;
  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var sha = fsx.sha256File(abs);
    var size = fs.statSync(abs).size;
    bytes += size;
    entries.push({ path: rel, bytes: size, sha256: sha });
  });
  var h = crypto.createHash("sha256");
  entries.forEach(function (e) {
    h.update(e.path + "\n" + e.bytes + "\n" + e.sha256 + "\n");
  });
  return {
    format: 1,
    scope: opts.name,
    runId: opts.runId || null,
    capturedAt: new Date().toISOString(),
    files: entries,
    counts: { files: entries.length, bytes: bytes },
    digest: h.digest("hex")
  };
}

/* Numeric-suffix sort key — the ordering invariant. */
function nameSortKey(name) {
  var m = NAME_RE.exec(String(name || ""));
  if (!m) return [String(name || ""), 0];
  var suffix = parseInt(m[2] || "0", 10);
  return [m[1], isNaN(suffix) ? 0 : suffix];
}

function compareNames(a, b) {
  var ka = nameSortKey(a);
  var kb = nameSortKey(b);
  if (ka[0] !== kb[0]) return ka[0] < kb[0] ? -1 : 1;
  return ka[1] - kb[1];
}

function uniqueName(dir, stamp) {
  var base = stamp + ".json";
  if (!fsx.pathExists(path.join(dir, base))) return base;
  var n = 2;
  while (fsx.pathExists(path.join(dir, stamp + "-" + n + ".json"))) n++;
  return stamp + "-" + n + ".json";
}

function listSnapshots(dir) {
  if (!fsx.isDir(dir)) return [];
  return fs.readdirSync(dir).filter(function (n) { return NAME_RE.test(n); }).sort(compareNames);
}

function readSnapshot(dir, name) {
  var res = fsx.readJsonTolerant(path.join(dir, name));
  return res.ok ? res.value : null;
}

function writeSnapshot(opts) {
  fsx.ensureDir(opts.dir);
  var stamp = fsx.nowStamp();
  var name = uniqueName(opts.dir, stamp);
  var doc = {
    format: opts.manifest.format,
    scope: opts.manifest.scope,
    runId: opts.manifest.runId,
    capturedAt: opts.manifest.capturedAt,
    digest: opts.manifest.digest,
    counts: opts.manifest.counts,
    files: opts.manifest.files
  };
  fsx.writeJsonAtomic(path.join(opts.dir, name), doc);
  return { name: name, file: path.join(opts.dir, name) };
}

/* Enforce the cap after a successful write; evict oldest by sort key. */
function capSnapshots(opts) {
  var names = listSnapshots(opts.dir);
  var evicted = [];
  while (names.length > opts.keep) {
    var oldest = names.shift();
    try {
      fs.rmSync(path.join(opts.dir, oldest));
      evicted.push(oldest);
    } catch (e) {
      /* no-silent-catch: best-effort cap, next run retries */
    }
  }
  return evicted;
}

/* Directional diff: a is older, b is newer. */
function diff(a, b) {
  var amap = {};
  var bmap = {};
  (a.files || []).forEach(function (e) { amap[e.path] = e; });
  (b.files || []).forEach(function (e) { bmap[e.path] = e; });
  var added = [];
  var removed = [];
  var changed = [];
  Object.keys(bmap).sort().forEach(function (p) {
    if (!amap[p]) added.push(p);
    else if (amap[p].sha256 !== bmap[p].sha256) changed.push(p);
  });
  Object.keys(amap).sort().forEach(function (p) {
    if (!bmap[p]) removed.push(p);
  });
  return { added: added, removed: removed, changed: changed };
}

/* Artifact integrity: recompute the digest from the stored entries. */
function digestOfManifest(manifest) {
  var h = crypto.createHash("sha256");
  (manifest.files || []).forEach(function (e) {
    h.update(e.path + "\n" + e.bytes + "\n" + e.sha256 + "\n");
  });
  return h.digest("hex");
}

module.exports = {
  capture: capture,
  uniqueName: uniqueName,
  listSnapshots: listSnapshots,
  readSnapshot: readSnapshot,
  writeSnapshot: writeSnapshot,
  capSnapshots: capSnapshots,
  diff: diff,
  digestOfManifest: digestOfManifest
};
