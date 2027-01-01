"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/sandbox/lib.js — transient operational directories.

   The lifecycle every code-validation and test fixture relies on:

     allocate  a fresh directory under <baseDir>/<runId>/<id> — strict:
               allocating an existing slot is an error, never silent reuse
     stage     copy exact sources in, then byte-verify every staged file
               against its source (verbatim staging — the battle-test
               discipline: what runs in the sandbox IS the real code)
     release   idempotent, and asserts the directory is really gone
     probe     allocate -> write -> read-back -> release, timed (health)
     sweep     the janitor: age-gated, capped, best-effort per directory
     releaseRun  release every slot of one run (after-run cleanup)

   The run-scoped layout (<baseDir>/<runId>/...) is what makes concurrent
   runs safe: each run sweeps only what is old, and releases only its own.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");

function allocate(opts) {
  var dir = path.join(opts.baseDir, opts.runId, opts.id);
  if (fsx.pathExists(dir)) throw new Error("sandbox already allocated: " + dir);
  fsx.ensureDir(dir);
  fsx.writeJsonAtomic(path.join(dir, "sandbox.json"), {
    runId: opts.runId, id: opts.id, allocatedAt: new Date().toISOString()
  });
  return dir;
}

function stage(opts) {
  var staged = 0;
  (opts.files || []).forEach(function (f) {
    var dest = path.join(opts.sandboxDir, f.dest);
    if (fsx.isDir(f.src)) {
      staged += fsx.copyTree(f.src, dest).files;
    } else {
      fsx.copyFileAtomic(f.src, dest);
      staged++;
    }
  });
  /* Verbatim-staging guarantee: every staged byte is verified. */
  var verified = 0;
  (opts.files || []).forEach(function (f) {
    var dest = path.join(opts.sandboxDir, f.dest);
    if (fsx.isDir(f.src)) {
      fsx.walkFiles(f.src).forEach(function (rel) {
        if (fsx.sha256File(path.join(f.src, rel)) !== fsx.sha256File(path.join(dest, rel))) {
          throw new Error("staged tree byte-mismatch: " + rel);
        }
        verified++;
      });
    } else {
      if (fsx.sha256File(f.src) !== fsx.sha256File(dest)) {
        throw new Error("staged file byte-mismatch: " + f.dest);
      }
      verified++;
    }
  });
  return { staged: staged, verified: verified };
}

function release(opts) {
  if (!fsx.pathExists(opts.sandboxDir)) return { released: false, alreadyGone: true };
  fsx.rmrf(opts.sandboxDir);
  if (fsx.pathExists(opts.sandboxDir)) throw new Error("sandbox survived release: " + opts.sandboxDir);
  return { released: true };
}

function probe(opts) {
  var t0 = Date.now();
  var dir = allocate({ baseDir: opts.baseDir, runId: opts.runId, id: "probe" });
  var allocateMs = Date.now() - t0;
  var marker = path.join(dir, "probe.txt");
  fsx.writeTextAtomic(marker, "probe-" + opts.runId);
  var back = fs.readFileSync(marker, "utf8");
  if (back !== "probe-" + opts.runId) throw new Error("sandbox probe read-back mismatch");
  var r = release({ sandboxDir: dir });
  return { ok: !!r.released, allocateMs: allocateMs, roundTripMs: Date.now() - t0 };
}

/* Janitor: remove run dirs older than maxAgeMs, capped at maxCount,
   best-effort per directory. Runs to keep pass their runIds. maxCount
   and maxAgeMs honor explicit values (including small ones) and fall
   back to defaults only when absent. */
function sweep(opts) {
  var baseDir = opts.baseDir;
  if (!fsx.isDir(baseDir)) return { swept: 0, kept: 0 };
  var keep = {};
  (opts.keepRunIds || []).forEach(function (id) { keep[id] = true; });
  var maxCount = typeof opts.maxCount === "number" ? opts.maxCount : 64;
  var maxAgeMs = typeof opts.maxAgeMs === "number" ? opts.maxAgeMs : 86400000;
  var now = Date.now();
  var swept = 0;
  var kept = 0;
  var runIds = fs.readdirSync(baseDir).sort();
  for (var i = 0; i < runIds.length; i++) {
    if (swept >= maxCount) break;
    var rid = runIds[i];
    if (keep[rid]) { kept++; continue; }
    var full = path.join(baseDir, rid);
    var ageMs = 0;
    try {
      ageMs = now - fs.statSync(full).mtimeMs;
    } catch (e) {
      continue; /* no-silent-catch: vanished between readdir and stat */
    }
    if (ageMs < maxAgeMs) { kept++; continue; }
    try {
      fsx.rmrf(full);
      swept++;
    } catch (e2) {
      /* no-silent-catch: best-effort, the next sweep retries */
    }
  }
  return { swept: swept, kept: kept };
}

/* Release every slot of one run — the after-run cleanup hook. A release
   that fails reports released:false WITHOUT alreadyGone — the caller can
   tell "already clean" from "survived the rmrf" and must. */
function releaseRun(opts) {
  var dir = path.join(opts.baseDir, opts.runId);
  if (!fsx.pathExists(dir)) return { released: false, alreadyGone: true };
  fsx.rmrf(dir);
  return { released: !fsx.pathExists(dir), alreadyGone: false };
}

module.exports = {
  allocate: allocate,
  stage: stage,
  release: release,
  probe: probe,
  sweep: sweep,
  releaseRun: releaseRun
};
