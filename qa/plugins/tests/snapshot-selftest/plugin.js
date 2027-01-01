"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/snapshot-selftest/plugin.js — snapshot semantics, pinned.

   Deterministic capture (same tree -> same digest), sorted entries,
   numeric-suffix name ordering (readdir order can never decide "newest"),
   collision suffixes, directional diffs, cap-after-write, manifest digest
   integrity, and the init-boundary retention validation (0 would wipe
   history every run; garbage would disable the cap) — against a fixture
   tree in an isolated sandbox slot.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var fsx = require("../../../core/services.js");

module.exports = {
  name: "snapshot-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Snapshot invariants: determinism, numeric-suffix ordering, diffs, caps, digest integrity",
  requires: ["snapshot", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var snap = ctx.services.snapshot;
    var slot = slotctx.openSlot(ctx, "snapshot-selftest");

    var proj = path.join(slot, "proj");
    fsx.ensureDir(path.join(proj, "sub"));
    fsx.writeTextAtomic(path.join(proj, "a.js"), "var a = 1;\n");
    fsx.writeTextAtomic(path.join(proj, "sub", "b.js"), "var b = 2;\n");

    function captureProj() {
      return snap.capture({ name: "t", root: proj, include: ["**"], exclude: [] });
    }

    var c1 = captureProj();
    var c2 = captureProj();
    t.eq(c1.digest, c2.digest, "same tree captures to the same digest");
    t.eq(c1.files.map(function (f) { return f.path; }), ["a.js", "sub/b.js"], "capture is sorted");
    t.eq(snap.digestOfManifest(c1), c1.digest, "digest recomputes from manifest lines");

    var dir = path.join(slot, "snaps");
    var w1 = snap.writeSnapshot({ dir: dir, manifest: c1 });
    t.ok(/\.json$/.test(w1.name), "snapshot written");

    /* Collision suffixes. */
    var dir2 = path.join(slot, "collide");
    fsx.ensureDir(dir2);
    fsx.writeTextAtomic(path.join(dir2, "20000101-000000.json"), "{}");
    t.eq(snap.uniqueName(dir2, "20000101-000000"), "20000101-000000-2.json", "collision gets -2 suffix");

    /* Numeric-suffix ordering: -10 sorts AFTER -2 (string sort would flip). */
    var dir3 = path.join(slot, "order");
    fsx.ensureDir(dir3);
    ["20000101-000000-10.json", "20000101-000000-2.json", "20000101-000000.json"].forEach(function (n) {
      fsx.writeTextAtomic(path.join(dir3, n), "{}");
    });
    t.eq(snap.listSnapshots(dir3), [
      "20000101-000000.json",
      "20000101-000000-2.json",
      "20000101-000000-10.json"
    ], "numeric suffix ordering (not string ordering)");

    /* Directional diff. */
    fsx.writeTextAtomic(path.join(proj, "a.js"), "var a = 2;\n");
    fsx.writeTextAtomic(path.join(proj, "c.js"), "var c = 3;\n");
    fsx.rmrf(path.join(proj, "sub"));
    var c3 = captureProj();
    var d = snap.diff(c1, c3);
    t.eq(d.added, ["c.js"], "diff added");
    t.eq(d.removed, ["sub/b.js"], "diff removed");
    t.eq(d.changed, ["a.js"], "diff changed");

    /* Cap after write. */
    var dir4 = path.join(slot, "capped");
    fsx.ensureDir(dir4);
    ["20000101-000000.json", "20000101-000100.json", "20000101-000200.json"].forEach(function (n) {
      fsx.writeTextAtomic(path.join(dir4, n), "{}");
    });
    var evicted = snap.capSnapshots({ dir: dir4, keep: 2 });
    t.eq(evicted, ["20000101-000000.json"], "cap evicts oldest first");
    t.eq(snap.listSnapshots(dir4).length, 2, "cap leaves keep");

    /* Read-back integrity. */
    var w2 = snap.writeSnapshot({ dir: dir, manifest: c3 });
    var back = snap.readSnapshot(dir, w2.name);
    t.ok(back && back.digest === c3.digest, "snapshot reads back with its digest");

    /* Retention is validated loudly at the init boundary (the backup
       discipline): keep 0 would wipe the whole history on every run and
       garbage would silently disable the cap. The refusal names the
       config key; a positive integer initializes. */
    var snapshotPlugin = require("../../tools/snapshot/plugin.js");
    function initSnapshot(retention) {
      return snapshotPlugin.init({
        config: { retention: retention, scopes: [] },
        paths: { locations: { snapshots: path.join(slot, "init-probe") } }
      });
    }
    var zeroError = null;
    try { initSnapshot(0); } catch (e) { zeroError = e; }
    t.ok(zeroError !== null && zeroError.message.indexOf("snapshot.config.retention") !== -1,
      "retention 0 refuses, naming the config key (it would wipe history)");
    var garbageError = null;
    try { initSnapshot("garbage"); } catch (e2) { garbageError = e2; }
    t.ok(garbageError !== null && garbageError.message.indexOf("snapshot.config.retention") !== -1,
      "garbage retention refuses, naming the config key (it would disable the cap)");
    var fractionError = null;
    try { initSnapshot(2.5); } catch (e3) { fractionError = e3; }
    t.ok(fractionError !== null, "fractional retention refuses");
    t.ok(!!initSnapshot(5).service, "a positive-integer retention initializes");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
