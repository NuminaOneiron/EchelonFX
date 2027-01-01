"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/backup/lib.js — content-addressed backup core.

   Semantics:
   - whole-set fingerprint: sha-256 chain over sorted (relpath, content-sha)
     pairs — two trees share a fingerprint iff the protected content is
     identical, which powers dedupe (an unchanged tree writes nothing);
   - version-major canonical ordering: a revert-created backup of an older
     tree must never outrank the most advanced archive;
   - byte verification: every stored object re-hashes to its name BEFORE
     acceptance — a torn or corrupt write is an error, never a green;
   - retention evicts the canonically-oldest version AFTER a successful
     write, then garbage-collects unreferenced content objects;
   - regression guard: a tree version marker OLDER than the newest archived
     version means the tree was reverted — backing it up as "newest" would
     lie, so the backup refuses.

   Division of labor with snapshot/version-control: backup holds bytes for
   restore; snapshots record what changed when; version-control owns the
   version marker and the adoption chain.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var crypto = require("crypto");
var fsx = require("../../../core/services.js");
var vcLib = require("../version-control/lib.js");

function objectsDir(storeDir) {
  return path.join(storeDir, "objects");
}

function versionsDir(storeDir) {
  return path.join(storeDir, "versions");
}

function indexFile(storeDir) {
  return path.join(storeDir, "index.json");
}

/* Sorted file list under root matching the include/exclude globs. */
function collectFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  return fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
}

/* The harness folder's project-relative protection glob. The qa folder is
   protected content by default — wherever the scan universe was narrowed,
   the harness that guards the project is itself guarded. Null when the
   harness lives outside the project tree (nothing walkable — including
   the Windows cross-drive case, where path.relative returns an absolute
   path that no project-relative glob could ever match). */
function qaIncludeGlob(opts) {
  var rel = path.relative(opts.projectRoot, opts.qaRoot).replace(/\\/g, "/");
  if (!rel || rel === "." || rel === ".." || rel.indexOf("../") === 0 || path.isAbsolute(rel)) return null;
  return rel + "/**";
}

/* Directories that directly contain a .gitignore file are self-declared
   ignore scopes (the runtime-locations convention): backing them up would
   duplicate resources the project has already declared ignorable. Returns
   one exclusion glob per such directory. The project root itself is exempt
   — a root .gitignore selects patterns, it does not ignore the whole
   project. The passed exclude list still prunes the walk, so already
   excluded stores (node_modules, configured locations) cost nothing. */
function gitignoredDirExclusions(opts) {
  var seen = {};
  var out = [];
  fsx.walkFiles(opts.root, { include: opts.include || ["**"], exclude: opts.exclude || [] }).forEach(function (rel) {
    if (path.basename(rel) !== ".gitignore") return;
    var dir = path.dirname(rel).replace(/\\/g, "/");
    if (!dir || dir === ".") return;
    if (!seen[dir]) {
      seen[dir] = true;
      out.push(dir + "/**");
    }
  });
  return out;
}

/* The resolved protection scope: the include universe with the harness
   folder guaranteed in (includeQa, default on) and the exclude set with
   self-ignoring directories out (excludeGitignoreDirs, default on). One
   resolution shared by the plugin's run and the registered service, so
   consumers (patch-rollback) protect exactly the domain backup protects.
   Ignore-marker detection covers the whole project tree — the exclusion
   set is a property of the tree, not of the include universe: a
   self-ignoring directory stays out even when the universe later widens. */
function protectionScope(opts) {
  var include = (opts.include || ["**"]).slice();
  if (opts.includeQa !== false) {
    var qaGlob = qaIncludeGlob({ projectRoot: opts.projectRoot, qaRoot: opts.qaRoot });
    if (qaGlob !== null && include.indexOf(qaGlob) === -1) include.push(qaGlob);
  }
  var exclude = (opts.exclude || []).slice();
  var ignored = 0;
  if (opts.excludeGitignoredDirs !== false) {
    gitignoredDirExclusions({ root: opts.projectRoot, include: ["**"], exclude: exclude }).forEach(function (pat) {
      if (exclude.indexOf(pat) === -1) {
        exclude.push(pat);
        ignored++;
      }
    });
  }
  return { include: include, exclude: exclude, gitignoredDirs: ignored };
}

/* Whole-set fingerprint: sha-256 over "relpath\ncontent-sha\n" lines,
   computed over the SORTED file list — the fingerprint is a function of
   the protected content alone, never of the caller's ordering. opts.shaOf
   (optional) supplies memoized per-file digests so the fingerprint pass
   and the entry pass hash each file exactly once. */
function fingerprintFiles(opts) {
  var h = crypto.createHash("sha256");
  var get = opts.shaOf || function (rel) { return fsx.sha256File(path.join(opts.root, rel)); };
  opts.files.slice().sort().forEach(function (rel) {
    h.update(rel + "\n" + get(rel) + "\n");
  });
  return h.digest("hex");
}

/* Version-major canonical order (the revert-trap defense): version asc,
   then createdAt, then name. Array-last is the newest archive. */
function sortVersions(versions) {
  versions.sort(function (a, b) {
    var va = typeof a.version === "number" ? a.version : 0;
    var vb = typeof b.version === "number" ? b.version : 0;
    if (va !== vb) return va < vb ? -1 : 1;
    var ka = (a.createdAt || "") + "|" + (a.name || "");
    var kb = (b.createdAt || "") + "|" + (b.name || "");
    return ka < kb ? -1 : (ka > kb ? 1 : 0);
  });
  return versions;
}

/* A corrupt index is a LOUD failure — never silently rebuilt. */
function loadIndex(storeDir) {
  var file = indexFile(storeDir);
  if (!fsx.pathExists(file)) return { versions: [] };
  var res = fsx.readJsonTolerant(file);
  if (!res.ok) return { corrupt: true, error: res.error, versions: [] };
  if (!res.value || !Array.isArray(res.value.versions)) {
    return { corrupt: true, error: "versions must be an array", versions: [] };
  }
  return { versions: res.value.versions };
}

function saveIndex(storeDir, versions) {
  fsx.writeJsonAtomic(indexFile(storeDir), { format: 1, versions: versions });
}

function readManifest(storeDir, name) {
  var res = fsx.readJsonTolerant(path.join(versionsDir(storeDir), name, "manifest.json"));
  return res.ok ? res.value : null;
}

function uniqueName(dir, base) {
  if (!fsx.pathExists(path.join(dir, base))) return base;
  var n = 2;
  while (fsx.pathExists(path.join(dir, base + "-" + n))) n++;
  return base + "-" + n;
}

/* performBackup({root, files, storeDir, markerDir, keep}).
   Returns {changed:false} on fingerprint dedupe, {blocked:true, reason} on
   refusal, or {changed:true, ...metrics} after a verified write. */
function performBackup(opts) {
  var storeDir = opts.storeDir;
  fsx.ensureDir(objectsDir(storeDir));
  fsx.ensureDir(versionsDir(storeDir));

  /* Per-run digest memo: fingerprint and entry passes share one hash per
   file (each file was already read once for the copy — hashing it twice
   more is pure waste on large trees). */
  var shaMemo = {};
  function shaOf(rel) {
    if (shaMemo[rel] === undefined) shaMemo[rel] = fsx.sha256File(path.join(opts.root, rel));
    return shaMemo[rel];
  }

  var idx = loadIndex(storeDir);
  if (idx.corrupt) {
    return {
      blocked: true,
      reason: "backup index corrupt (" + idx.error + ") — inspect " + indexFile(storeDir) +
        "; delete it only if you accept losing the archive history"
    };
  }
  sortVersions(idx.versions);
  var latest = idx.versions.length ? idx.versions[idx.versions.length - 1] : null;

  var fp = fingerprintFiles({ root: opts.root, files: opts.files, shaOf: shaOf });
  if (latest && latest.fingerprint === fp) {
    return { changed: false, fingerprint: fp, version: latest.version, files: opts.files.length };
  }

  /* Version axis: the tree's marker when present, else the archive counter.
     An archived number is never reused. */
  var marker = opts.markerDir
    ? vcLib.readVersionMarker({ markerDir: opts.markerDir, markerPattern: opts.markerPattern })
    : { version: null };
  if (marker.violation) {
    return {
      blocked: true,
      reason: "version marker violation in " + opts.markerDir + " (multiple markers) — resolve first"
    };
  }
  var version = (marker.version !== null && marker.version !== undefined)
    ? marker.version
    : (latest ? latest.version + 1 : 1);
  var taken = {};
  idx.versions.forEach(function (v) { taken[v.version] = true; });
  while (taken[version]) version++;

  /* Regression guard: an older marker means a reverted tree. */
  if (latest && marker.version !== null && marker.version !== undefined && marker.version < latest.version) {
    return {
      blocked: true,
      reason: "tree version marker (" + marker.version + ") is older than newest archived version (" +
        latest.version + ") — reverted tree; backup refused"
    };
  }

  var entries = [];
  var newObjects = 0;
  var verifiedBytes = 0;
  opts.files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var sha = shaOf(rel);
    var objPath = path.join(objectsDir(storeDir), sha);
    if (!fsx.pathExists(objPath)) {
      fsx.copyFileAtomic(abs, objPath);
      newObjects++;
    }
    var storedSha = fsx.sha256File(objPath);
    if (storedSha !== sha) {
      throw new Error("object byte-verification failed for " + rel + " (expected " + sha + ", got " + storedSha + ")");
    }
    verifiedBytes += fs.statSync(abs).size;
    entries.push({ path: rel, sha256: sha });
  });

  var name = uniqueName(versionsDir(storeDir), "v" + version);
  var versionDir = path.join(versionsDir(storeDir), name);
  fsx.ensureDir(versionDir);
  var manifest = {
    format: 1,
    version: version,
    createdAt: new Date().toISOString(),
    fingerprint: fp,
    files: entries
  };
  fsx.writeJsonAtomic(path.join(versionDir, "manifest.json"), manifest);

  idx.versions.push({
    version: version, fingerprint: fp, createdAt: manifest.createdAt,
    files: entries.length, name: name,
    /* The object set travels in the index: the GC pass need not re-read
       every retained manifest on changed runs (entries written before
       this field existed fall back to the manifest read). */
    objects: entries.map(function (e) { return e.sha256; }).sort()
  });
  sortVersions(idx.versions);

  /* Retention: evict canonically-oldest AFTER the successful write. */
  var evicted = [];
  while (idx.versions.length > opts.keep) {
    var oldest = idx.versions.shift();
    fsx.rmrf(path.join(versionsDir(storeDir), oldest.name));
    evicted.push(oldest.name);
  }

  /* Content GC: objects referenced by no remaining version are garbage.
     Reference sets come from the index entries when present (objects
     written since the index carried them) and from the manifests only
     for legacy entries without one. */
  var referenced = {};
  idx.versions.forEach(function (v) {
    if (Array.isArray(v.objects)) {
      v.objects.forEach(function (sha) { referenced[sha] = true; });
      return;
    }
    var m = readManifest(storeDir, v.name);
    if (m && Array.isArray(m.files)) m.files.forEach(function (e) { referenced[e.sha256] = true; });
  });
  var gc = 0;
  fs.readdirSync(objectsDir(storeDir)).forEach(function (sha) {
    if (!referenced[sha]) {
      try {
        fs.rmSync(path.join(objectsDir(storeDir), sha));
        gc++;
      } catch (e) {
        /* no-silent-catch: best-effort GC, the next run retries */
      }
    }
  });

  saveIndex(storeDir, idx.versions);
  return {
    changed: true, version: version, fingerprint: fp,
    files: entries.length, newObjects: newObjects, verifiedBytes: verifiedBytes,
    evicted: evicted, gcObjects: gc
  };
}

/* Restore a version's files into destRoot, byte-verified per file.
   Manifest paths are untrusted data: every entry must be a safe relative
   path that resolves strictly inside destRoot (the packager's
   isSafeEntryName discipline) — a crafted {"path": "../outside/x"} is a
   loud refusal naming the entry, never a write outside the tree. */
function restoreVersion(opts) {
  if (!opts.manifest || !Array.isArray(opts.manifest.files)) {
    throw new Error("restoreVersion: manifest.files missing");
  }
  var restored = 0;
  opts.manifest.files.forEach(function (e) {
    var violation = fsx.relPathViolation(opts.destRoot, e.path);
    if (violation) {
      throw new Error('restoreVersion: refusing manifest entry "' + e.path + '" — ' + violation);
    }
    var objPath = path.join(objectsDir(opts.storeDir), e.sha256);
    if (!fsx.pathExists(objPath)) throw new Error("object missing for " + e.path);
    if (fsx.sha256File(objPath) !== e.sha256) throw new Error("object corrupt for " + e.path);
    fsx.copyFileAtomic(objPath, path.join(opts.destRoot, e.path));
    restored++;
  });
  return { restored: restored };
}

/* Post-run audit: latest manifest re-reads, deterministic sample re-hashes. */
function verifyLatest(opts) {
  var idx = loadIndex(opts.storeDir);
  if (idx.corrupt) return { ok: false, reason: "index corrupt: " + idx.error };
  if (!idx.versions.length) return { ok: true, note: "no versions archived yet" };
  sortVersions(idx.versions);
  var latest = idx.versions[idx.versions.length - 1];
  var manifest = readManifest(opts.storeDir, latest.name);
  if (!manifest) return { ok: false, reason: "latest manifest unreadable: " + latest.name };
  var limit = opts.sampleCount === undefined ? 25 : opts.sampleCount;
  var sample = manifest.files.slice(0, limit);
  for (var i = 0; i < sample.length; i++) {
    var objPath = path.join(objectsDir(opts.storeDir), sample[i].sha256);
    if (!fsx.pathExists(objPath)) return { ok: false, reason: "object missing: " + sample[i].path };
    if (fsx.sha256File(objPath) !== sample[i].sha256) {
      return { ok: false, reason: "object hash mismatch: " + sample[i].path };
    }
  }
  return { ok: true, version: latest.version, files: manifest.files.length, sampled: sample.length };
}

/* Lightweight pre-mutation guard (used before fix-mode rewrites): copy the
   given absolute files into guardDir/<runId>/, byte-verified, with a
   manifest. Not part of the version archive — a cheap explicit safety net. */
function guardFiles(opts) {
  var guardDir = path.join(opts.guardDir, opts.runId);
  fsx.ensureDir(guardDir);
  var entries = [];
  opts.files.forEach(function (abs) {
    var sha = fsx.sha256File(abs);
    var dest = path.join(guardDir, sha);
    if (!fsx.pathExists(dest)) fsx.copyFileAtomic(abs, dest);
    if (fsx.sha256File(dest) !== sha) throw new Error("guard byte-verification failed: " + abs);
    entries.push({ path: abs, sha256: sha });
  });
  fsx.writeJsonAtomic(path.join(guardDir, "manifest.json"), {
    format: 1, runId: opts.runId, createdAt: new Date().toISOString(), files: entries
  });
  return { guardDir: guardDir, files: entries.length };
}

module.exports = {
  collectFiles: collectFiles,
  qaIncludeGlob: qaIncludeGlob,
  gitignoredDirExclusions: gitignoredDirExclusions,
  protectionScope: protectionScope,
  sortVersions: sortVersions,
  loadIndex: loadIndex,
  readManifest: readManifest,
  performBackup: performBackup,
  restoreVersion: restoreVersion,
  verifyLatest: verifyLatest,
  guardFiles: guardFiles,
  objectsDir: objectsDir
};
