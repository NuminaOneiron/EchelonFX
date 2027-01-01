"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/version-control/lib.js — version marker + adoption chain.

   Two mechanisms:

   1. Version marker:
      exactly ONE 0-byte sentinel file in the marker directory, named by a
      CONFIGURABLE pattern with "N" as the version-number placeholder —
      the shipped default "vN" names markers v1, v2, ... (version 0 is
      v0). Non-zero-size files with marker names are NEVER touched
      (safety guard). Zero markers -> create version 1; one -> advance to
      N+1; a violation (2+) -> consolidate to the highest version
      WITHOUT incrementing (cleanup must not skip a number).

   2. Adoption chain (the daemon's adopt-on-green semantics): a baseline
      manifest is the last known-good state. Every run captures the current
      state and diffs it against the baseline; a genuinely new content
      fingerprint advances the marker exactly once and stages the capture
      as pending; a green aggregate adopts the pending capture as the new
      baseline, a red one does not. The baseline can therefore only ever
      move forward through green runs.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var configLib = require("../../../core/config.js");

var MARKER_PATTERN_DEFAULT = "vN";
var JOURNAL_KEEP = 1000;
var JOURNAL_KEEP_AFTER_ROTATE = 900;

// ── Version marker ───────────────────────────────────────────────────────────

function escapeRe(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

/* Compile a marker naming pattern: a file name containing exactly one
   "N" — the version-number placeholder. "vN" names markers v0, v1, v2,
   ...; "release-N" names release-0, release-1, ... The marker directory
   and the pattern are both configuration (markerDir, markerPattern);
   invalid patterns throw — loud, never a silent fallback. */
function compileMarkerPattern(pattern) {
  var p = pattern === undefined || pattern === null ? MARKER_PATTERN_DEFAULT : String(pattern);
  var parts = p.split("N");
  if (p === "" || parts.length !== 2) {
    throw new Error('markerPattern must contain exactly one "N" placeholder, got: ' + JSON.stringify(p));
  }
  if (p.indexOf("/") !== -1 || p.indexOf("\\") !== -1) {
    throw new Error("markerPattern must be a file name, not a path, got: " + JSON.stringify(p));
  }
  return {
    prefix: parts[0],
    suffix: parts[1],
    re: new RegExp("^" + escapeRe(parts[0]) + "(\\d+)" + escapeRe(parts[1]) + "$")
  };
}

/* The marker file name for version n under the given pattern. */
function markerName(pattern, n) {
  var c = compileMarkerPattern(pattern);
  return c.prefix + n + c.suffix;
}

function scanMarkers(opts) {
  var compiled = compileMarkerPattern(opts.pattern);
  var found = [];
  var names;
  try {
    names = fs.readdirSync(opts.markerDir).sort();
  } catch (e) {
    /* no-silent-catch: an unreadable marker dir surfaces as "no marker"
       (a missing dir is version 0 — the seeding path) */
    return found;
  }
  names.forEach(function (name) {
    var m = compiled.re.exec(name);
    if (!m) return;
    var version = parseInt(m[1], 10);
    /* Canonical rendering only — "v07" is not a marker for 7. */
    if (compiled.prefix + String(version) + compiled.suffix !== name) return;
    var st = null;
    try {
      st = fs.statSync(path.join(opts.markerDir, name));
    } catch (e2) {
      /* no-silent-catch: unstatable (broken symlink, vanishing race) —
       "never touched" is the safe direction; it is not counted as a
       marker and never deleted */
      found.push({ name: name, version: null, nonZero: true });
      return;
    }
    if (st.size === 0) {
      found.push({ name: name, version: version });
    } else {
      /* Non-zero-size files with marker names are never touched. */
      found.push({ name: name, version: null, nonZero: true });
    }
  });
  return found;
}

function readVersionMarker(opts) {
  var markers = scanMarkers(opts).filter(function (m) { return !m.nonZero; });
  if (markers.length === 1) return { version: markers[0].version };
  if (markers.length > 1) return { violation: true, markers: markers.map(function (m) { return m.name; }) };
  return { version: null };
}

/* Relative paths of the current marker files under a scan root — the
   exclusion list every content capture (backup sets, rollback scopes, the
   adoption capture) subtracts so the sentinel never becomes content: a
   marker inside its own fingerprint would pump the version every run, and
   a marker in a rollback scope would be planned as a casualty. Returns []
   when the marker dir lies outside the root (containment checked exactly
   — ".."-prefixed AND absolute results, the Windows cross-drive case,
   are both out-of-root). */
function markerRelPaths(opts) {
  var out = [];
  scanMarkers({ markerDir: opts.markerDir, pattern: opts.pattern }).forEach(function (m) {
    if (m.nonZero) return;
    var rel = path.relative(opts.root, path.join(opts.markerDir, m.name)).replace(/\\/g, "/");
    if (!rel || rel === "." || rel === ".." || rel.indexOf("../") === 0 || path.isAbsolute(rel)) return;
    if (out.indexOf(rel) === -1) out.push(rel);
  });
  return out;
}

/* A rename may never clobber a non-zero-size file that happens to carry the
   target name — that file is not a marker and is never touched. */
function assertTargetFree(dir, name) {
  var full = path.join(dir, name);
  if (fsx.pathExists(full) && fs.statSync(full).size !== 0) {
    throw new Error("refusing to touch non-zero-size file: " + full);
  }
}

/* Advance the version marker. Returns {from, to, consolidated}. */
function advanceVersionMarker(opts) {
  var dir = opts.markerDir;
  var nameFor = function (n) { return markerName(opts.pattern, n); };
  var valid = scanMarkers(opts).filter(function (m) { return !m.nonZero; });
  if (valid.length === 0) {
    assertTargetFree(dir, nameFor(1));
    fsx.writeTextAtomic(path.join(dir, nameFor(1)), "");
    return { from: null, to: 1, consolidated: false };
  }
  if (valid.length === 1) {
    var next = valid[0].version + 1;
    assertTargetFree(dir, nameFor(next));
    fs.renameSync(path.join(dir, valid[0].name), path.join(dir, nameFor(next)));
    return { from: valid[0].version, to: next, consolidated: false };
  }
  /* Violation: consolidate to the HIGHEST version without incrementing.
     The canonical marker is written FIRST and only then are the others
     removed — a crash mid-consolidation leaves a violation (recovered on
     the next run), never the zero-marker state that would reseed from v1
     and trip backup's revert guard. */
  var max = 0;
  valid.forEach(function (m) { if (m.version > max) max = m.version; });
  assertTargetFree(dir, nameFor(max));
  var keepName = nameFor(max);
  if (!fsx.pathExists(path.join(dir, keepName))) {
    fsx.writeTextAtomic(path.join(dir, keepName), "");
  }
  valid.forEach(function (m) {
    if (m.name === keepName) return;
    try { fs.rmSync(path.join(dir, m.name)); } catch (e) { /* no-silent-catch: idempotent cleanup */ }
  });
  return { from: null, to: max, consolidated: true };
}

// ── State, journal, baseline ─────────────────────────────────────────────────

function stateFile(vcDir) { return path.join(vcDir, "vc-state.json"); }
function baselineFile(vcDir) { return path.join(vcDir, "baseline.json"); }
function pendingFile(vcDir) { return path.join(vcDir, "pending.json"); }
function journalFile(vcDir) { return path.join(vcDir, "journal.jsonl"); }
function adoptionTransactionFile(vcDir) { return path.join(vcDir, "adoption-transaction.json"); }

function loadState(vcDir) {
  var defaults = { format: 1, baselineDigest: null, lastAdvancedDigest: null, journalRotated: 0 };
  var res = fsx.readJsonTolerant(stateFile(vcDir));
  if (res.ok && configLib.isPlainObject(res.value)) return configLib.deepMerge(defaults, res.value);
  return defaults;
}

function saveState(vcDir, state) {
  fsx.writeJsonAtomic(stateFile(vcDir), state);
}

/* Bounded append-only journal with a rotation trace. The line count is
   only recomputed once the file passes a byte floor (the rotation
   threshold in bytes) — the common append stays O(1), rotation stays
   bounded, and a journal slightly over the line budget simply rotates on
   a later append. */
var JOURNAL_ROTATE_BYTES = 200000;

function journalAppend(vcDir, event) {
  var file = journalFile(vcDir);
  fsx.ensureDir(vcDir);
  var line = JSON.stringify(configLib.sortKeys({
    at: new Date().toISOString(), type: event.type, data: event.data || {}
  })) + "\n";
  fs.appendFileSync(file, line);
  var rotated = 0;
  try {
    if (fs.statSync(file).size > JOURNAL_ROTATE_BYTES) {
      var lines = fs.readFileSync(file, "utf8").split("\n").filter(Boolean);
      if (lines.length > JOURNAL_KEEP) {
        fsx.writeTextAtomic(file, lines.slice(lines.length - JOURNAL_KEEP_AFTER_ROTATE).join("\n") + "\n");
        rotated = lines.length - JOURNAL_KEEP_AFTER_ROTATE;
        var st = loadState(vcDir);
        st.journalRotated = (st.journalRotated || 0) + rotated;
        saveState(vcDir, st);
      }
    }
  } catch (e) {
    /* no-silent-catch: journal capping is best-effort */
  }
  return rotated;
}

/* The first capture is a candidate, not an immediate baseline. The caller
   stages it and the post-finalization commit adopts it only after the whole
   QA run is green. */
function ensureBaseline(opts) {
  var file = baselineFile(opts.vcDir);
  if (!fsx.pathExists(file)) {
    return { missing: true, baseline: null };
  }
  var res = fsx.readJsonTolerant(file);
  if (!res.ok || !res.value) throw new Error("baseline.json unreadable: " + (res.error || "empty"));
  return { missing: false, baseline: res.value };
}

/* Stage a pending capture (candidate next baseline). */
function stagePending(opts) {
  fsx.writeJsonAtomic(pendingFile(opts.vcDir), opts.capture);
}

function readPending(vcDir) {
  if (!fsx.pathExists(pendingFile(vcDir))) return null;
  var res = fsx.readJsonTolerant(pendingFile(vcDir));
  return res.ok ? res.value : null;
}

function clearPending(vcDir) {
  if (fsx.pathExists(pendingFile(vcDir))) fs.rmSync(pendingFile(vcDir));
}

/* Complete a prepared adoption. Recovery always rolls forward: the
   transaction file is written only after the harness has passed every
   pre-commit finalizer, so its presence is durable evidence that adoption
   was authorized. Each step is idempotent and the transaction is removed
   only after baseline, state, and journal are consistent. */
function completeAdoption(vcDir, transaction) {
  var capture = transaction.capture;
  if (!capture || typeof capture.digest !== "string" || !capture.digest) {
    throw new Error("adoption transaction is missing a valid capture digest");
  }
  fsx.writeJsonAtomic(baselineFile(vcDir), capture);
  var st = loadState(vcDir);
  st.baselineDigest = capture.digest;
  st.lastAdvancedDigest = capture.digest;
  saveState(vcDir, st);

  var txId = transaction.transactionId || capture.digest;
  var journalPath = journalFile(vcDir);
  var alreadyJournaled = false;
  if (fsx.pathExists(journalPath)) {
    var journalText = fs.readFileSync(journalPath, "utf8");
    alreadyJournaled = journalText.indexOf('"transactionId":"' + txId + '"') !== -1;
  }
  if (!alreadyJournaled) {
    journalAppend(vcDir, {
      type: "adopt-green",
      data: { digest: capture.digest, transactionId: txId }
    });
  }

  var pending = readPending(vcDir);
  if (pending && pending.digest === capture.digest) clearPending(vcDir);
  var txFile = adoptionTransactionFile(vcDir);
  if (fsx.pathExists(txFile)) fs.rmSync(txFile);
}

/* Recover an interrupted post-green adoption before any new capture is
   evaluated. A malformed journal is not silently discarded. */
function recoverAdoption(vcDir) {
  var file = adoptionTransactionFile(vcDir);
  if (!fsx.pathExists(file)) return false;
  var res = fsx.readJsonTolerant(file);
  if (!res.ok || !configLib.isPlainObject(res.value) || !res.value.capture) {
    throw new Error("adoption transaction unreadable: " + (res.error || "invalid transaction"));
  }
  completeAdoption(vcDir, res.value);
  return true;
}

/* Prepare durable intent before touching baseline/state. A crash at any
   subsequent point is repaired by recoverAdoption() on the next run. */
function adopt(opts) {
  var capture = opts.capture;
  var transaction = {
    format: 1,
    transactionId: capture.digest,
    capture: capture,
    preparedAt: new Date().toISOString()
  };
  fsx.writeJsonAtomic(adoptionTransactionFile(opts.vcDir), transaction);
  completeAdoption(opts.vcDir, transaction);
}

module.exports = {
  compileMarkerPattern: compileMarkerPattern,
  markerName: markerName,
  readVersionMarker: readVersionMarker,
  markerRelPaths: markerRelPaths,
  advanceVersionMarker: advanceVersionMarker,
  loadState: loadState,
  saveState: saveState,
  journalAppend: journalAppend,
  ensureBaseline: ensureBaseline,
  stagePending: stagePending,
  readPending: readPending,
  clearPending: clearPending,
  recoverAdoption: recoverAdoption,
  adopt: adopt
};
