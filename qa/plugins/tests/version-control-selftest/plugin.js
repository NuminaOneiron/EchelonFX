"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/version-control-selftest/plugin.js — version marker and
   adoption chain, pinned.

   Marker rules (naming is DATA — the markerPattern config, "vN" by
   default): seed from zero, advance, violation consolidation to the
   highest WITHOUT incrementing, non-zero-size files never clobbered,
   custom patterns, invalid patterns refused, marker paths excluded from
   content captures. Chain rules: first run adopts the baseline, pending
   staging, adopt-on-green, journal appends.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var fsx = require("../../../core/services.js");

module.exports = {
  name: "version-control-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Version-control invariants: marker seed/advance/consolidate, clobber refusal, baseline adoption chain",
  requires: ["version-control", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var vc = ctx.services["version-control"];
    var slot = slotctx.openSlot(ctx, "version-control-selftest");

    /* ── Marker semantics (default pattern vN) ── */
    var markerDir = path.join(slot, "markers");
    fsx.ensureDir(markerDir);
    t.eq(vc.readVersionMarker({ markerDir: markerDir, pattern: "vN" }).version, null,
      "no marker reads null");

    var a1 = vc.advanceVersionMarker({ markerDir: markerDir, pattern: "vN" });
    t.eq([a1.from, a1.to], [null, 1], "zero markers seed v1 (default pattern)");
    t.ok(fsx.isFile(path.join(markerDir, "v1")), "sentinel file v1 exists");

    var a2 = vc.advanceVersionMarker({ markerDir: markerDir, pattern: "vN" });
    t.eq([a2.from, a2.to], [1, 2], "single marker advances by one");
    t.ok(!fsx.pathExists(path.join(markerDir, "v1")), "old sentinel renamed away");

    fsx.writeTextAtomic(path.join(markerDir, "v9"), "");
    var a3 = vc.advanceVersionMarker({ markerDir: markerDir, pattern: "vN" });
    t.ok(a3.consolidated && a3.to === 9, "violation consolidates to highest without incrementing");
    t.ok(!fsx.pathExists(path.join(markerDir, "v2")), "consolidation removed the old markers");

    /* A non-canonical rendering is not a marker; a non-zero-size file
       with a marker name is never clobbered. */
    var markerDir2 = path.join(slot, "markers-guard");
    fsx.ensureDir(markerDir2);
    fsx.writeTextAtomic(path.join(markerDir2, "v07"), "");
    t.eq(vc.readVersionMarker({ markerDir: markerDir2, pattern: "vN" }).version, null,
      "non-canonical name v07 is not a marker");
    fsx.writeTextAtomic(path.join(markerDir2, "v1"), "");
    fsx.writeTextAtomic(path.join(markerDir2, "v2"), "precious data, not a marker");
    t.throws(function () {
      vc.advanceVersionMarker({ markerDir: markerDir2, pattern: "vN" });
    }, "advance refuses to clobber a non-zero-size target");

    /* ── Marker naming is configurable data ── */
    t.eq(vc.markerName("vN", 14), "v14", "markerName renders vN");
    t.eq(vc.markerName("release-N", 3), "release-3", "markerName renders custom patterns");
    var customDir = path.join(slot, "markers-custom");
    fsx.ensureDir(customDir);
    var c1 = vc.advanceVersionMarker({ markerDir: customDir, pattern: "release-N" });
    t.eq([c1.from, c1.to], [null, 1], "custom pattern seeds release-1");
    t.ok(fsx.isFile(path.join(customDir, "release-1")), "custom sentinel release-1 exists");
    var c2 = vc.advanceVersionMarker({ markerDir: customDir, pattern: "release-N" });
    t.eq([c2.from, c2.to], [1, 2], "custom pattern advances release-1 -> release-2");
    t.eq(
      vc.readVersionMarker({ markerDir: customDir, pattern: "vN" }).version,
      null,
      "a vN scan does not see release-N markers (patterns are disjoint)"
    );
    t.throws(function () { vc.compileMarkerPattern("version"); },
      "pattern without the N placeholder is refused");
    t.throws(function () { vc.compileMarkerPattern("a/bN"); },
      "pattern with a path separator is refused");

    /* Marker files are excluded from content captures by relative path. */
    var capRoot = path.join(slot, "caproot");
    fsx.ensureDir(capRoot);
    fsx.writeTextAtomic(path.join(capRoot, "v14"), "");
    fsx.writeTextAtomic(path.join(capRoot, "real.js"), "var x = 1;\n");
    t.eq(vc.markerRelPaths({ markerDir: capRoot, pattern: "vN", root: capRoot }), ["v14"],
      "markerRelPaths returns the marker relative to the scan root");
    t.eq(vc.markerRelPaths({ markerDir: capRoot, pattern: "vN", root: path.join(slot, "elsewhere") }), [],
      "marker outside the scan root yields no exclusion");

    /* ── Adoption chain ── */
    var vcDir = path.join(slot, "vc");
    fsx.ensureDir(vcDir);
    function fakeCapture(digest) {
      return {
        format: 1, scope: "t", runId: null, capturedAt: "2026-01-01T00:00:00Z",
        digest: digest, counts: { files: 1, bytes: 5 },
        files: [{ path: "a.js", bytes: 5, sha256: "x" + digest }]
      };
    }
    var eb = vc.ensureBaseline({ vcDir: vcDir, capture: fakeCapture("d1") });
    t.ok(eb.missing, "first ensureBaseline identifies a missing baseline");
    t.ok(!fsx.pathExists(path.join(vcDir, "baseline.json")), "first capture is not adopted before the green commit");
    vc.stagePending({ vcDir: vcDir, capture: fakeCapture("d1") });
    vc.adopt({ vcDir: vcDir, capture: vc.readPending(vcDir) });
    t.eq(vc.loadState(vcDir).baselineDigest, "d1", "first green commit creates the baseline");
    t.ok(!vc.ensureBaseline({ vcDir: vcDir, capture: fakeCapture("d1") }).missing, "existing baseline is kept");

    vc.stagePending({ vcDir: vcDir, capture: fakeCapture("d2") });
    t.eq(vc.readPending(vcDir).digest, "d2", "pending staged");

    vc.adopt({ vcDir: vcDir, capture: vc.readPending(vcDir) });
    vc.clearPending(vcDir);
    t.ok(!vc.readPending(vcDir), "pending cleared after adoption");
    t.eq(vc.loadState(vcDir).baselineDigest, "d2", "adoption moves the baseline digest");

    /* Simulate a crash after the durable transaction intent was written but
       before baseline/state/journal cleanup completed. Recovery must roll
       forward idempotently and clear the matching pending candidate. */
    vc.stagePending({ vcDir: vcDir, capture: fakeCapture("d3") });
    fsx.writeJsonAtomic(path.join(vcDir, "adoption-transaction.json"), {
      format: 1,
      transactionId: "d3",
      capture: fakeCapture("d3"),
      preparedAt: "2026-01-01T00:00:00Z"
    });
    t.ok(vc.recoverAdoption(vcDir), "interrupted adoption transaction is recovered");
    t.eq(vc.loadState(vcDir).baselineDigest, "d3", "recovery advances baseline state");
    t.ok(!vc.readPending(vcDir), "recovery clears the matching pending candidate");
    t.ok(!fsx.pathExists(path.join(vcDir, "adoption-transaction.json")),
      "recovery removes the completed transaction record");
    t.ok(!vc.recoverAdoption(vcDir), "recovery is idempotent after transaction removal");

    vc.journalAppend(vcDir, { type: "selftest-event", data: { note: "pin" } });
    t.ok(
      fs.readFileSync(path.join(vcDir, "journal.jsonl"), "utf8").indexOf("selftest-event") !== -1,
      "journal appends events"
    );

    /* ── Cross-platform path-safety invariants (manifest discipline) ──
       Manifests move between Linux and Windows machines, so the safe-name
       rule must be platform-independent: a drive form ("C:/evil.js") is an
       absolute path on Windows but Path-relative on Linux — the rule cannot
       consult the local OS, it refuses the shape outright. */
    t.ok(fsx.isSafeRelPath("src/a.js"), "plain relative paths are accepted");
    t.ok(fsx.isSafeRelPath("src/sub/a.js"), "deep relative paths are accepted");
    t.ok(!fsx.isSafeRelPath("../escape.js"), "traversal escapes are rejected");
    t.ok(!fsx.isSafeRelPath("a/.."), "trailing .. traversal is rejected");
    t.ok(!fsx.isSafeRelPath("/abs.js"), "absolute paths are rejected");
    t.ok(!fsx.isSafeRelPath("C:\\escape.js"), "backslash paths are rejected (manifest discipline)");
    t.ok(!fsx.isSafeRelPath("C:/escape.js"), "drive-form paths are rejected on any runtime");
    t.ok(!fsx.isSafeRelPath("\\\\server\\share\\f.js"), "UNC paths are rejected");
    t.ok(!fsx.isSafeRelPath("~/escape.js"), "home-relative paths are rejected");
    t.ok(!fsx.isSafeRelPath("a//b"), "empty path segments are rejected");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
