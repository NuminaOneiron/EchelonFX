"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/patch-rollback-selftest/plugin.js — rollback, pinned.

   The lib is loaded directly (the tool itself ships disabled — an
   operator tool, not a run gate), exactly like the disabled-tool
   precedent: the real module, never a re-implementation. The drill:
   two versions through the REAL backup lib, plan against latest
   (identical), plan against previous (rewrite/create/delete), guarded
   apply with dmp patches, re-plan all-identical, and the target
   manifest's shas hold after the rollback.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var backupLib = require("../../tools/backup/lib.js");
var rollbackLib = require("../../tools/patch-rollback/lib.js");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");

module.exports = {
  name: "patch-rollback-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Patch-rollback invariants: plan ops, dmp rewrites, guarded apply, re-plan identical",
  requires: ["backup", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var slot = slotctx.openSlot(ctx, "patch-rollback-selftest");
    var tree = path.join(slot, "tree");
    var store = path.join(slot, "store");

    var V1 = { "a.txt": "line one\nline two\nline three\n", "b.txt": "keep me\n" };
    var V2 = {
      "a.txt": "line one\nline two MODIFIED\nline three\nline four\n",
      "c.txt": "new file\n"
    };

    slotctx.writeFixtures(tree, V1);
    backupLib.performBackup({ root: tree, files: Object.keys(V1), storeDir: store, markerDir: null, keep: 10 });
    fsx.rmrf(path.join(tree, "b.txt"));
    slotctx.writeFixtures(tree, V2);
    backupLib.performBackup({ root: tree, files: Object.keys(V2), storeDir: store, markerDir: null, keep: 10 });

    function planAgainst(target) {
      return rollbackLib.planRollback({
        root: tree, storeDir: store, target: target,
        include: ["**"], exclude: []
      });
    }

    var pLatest = planAgainst("latest");
    t.eq(pLatest.rewrites + pLatest.creates + pLatest.deletes, 0,
      "plan vs latest (tree == v2) is all-identical");

    var pPrev = planAgainst("previous");
    t.eq(pPrev.rewrites, 1, "plan vs previous: one rewrite (a.txt)");
    t.eq(pPrev.creates, 1, "plan vs previous: one create (b.txt)");
    t.eq(pPrev.deletes, 1, "plan vs previous: one delete (c.txt)");
    var opsBy = {};
    pPrev.ops.forEach(function (o) { opsBy[o.op + ":" + o.file] = true; });
    t.ok(opsBy["rewrite:a.txt"] && opsBy["create:b.txt"] && opsBy["delete:c.txt"],
      "plan ops name the exact files");

    var guardDir = path.join(slot, "guard");
    var guardedFiles = [];
    var applied = rollbackLib.applyRollback({
      root: tree, storeDir: store, target: "previous",
      include: ["**"], exclude: [],
      guard: function (g) {
        guardedFiles = g.files.slice();
        backupLib.guardFiles({ guardDir: guardDir, runId: "selftest", files: g.files });
      },
      guardDir: guardDir,
      runId: "selftest"
    });
    t.ok(applied.verified === true, "apply completes verified");
    t.ok(guardedFiles.indexOf(path.join(tree, "a.txt")) !== -1 &&
      guardedFiles.indexOf(path.join(tree, "c.txt")) !== -1,
      "guard covers the rewrite and the delete (existing files being mutated)");
    t.ok(guardedFiles.indexOf(path.join(tree, "b.txt")) === -1,
      "guard never covers a create (nothing exists to guard yet)");
    var viaDmp = {};
    (applied.applied || []).forEach(function (a) { viaDmp[a.file] = a.viaDmp; });
    t.ok(viaDmp["a.txt"] === true, "a.txt rolled back through a dmp patch");
    t.eq(fsx.sha256File(path.join(tree, "a.txt")), fsx.sha256String(V1["a.txt"]),
      "a.txt is byte-identical to v1 after the rollback");
    t.ok(fsx.pathExists(path.join(tree, "b.txt")), "b.txt re-created from the object store");
    t.ok(!fsx.pathExists(path.join(tree, "c.txt")), "c.txt deleted");
    t.eq(fsx.sha256File(path.join(tree, "b.txt")), fsx.sha256String(V1["b.txt"]),
      "re-created b.txt is byte-identical to v1");

    /* After rolling back to v1, planning against previous (== v1) must be
       all-identical: what stands after the run is what was verified. */
    var afterPrev = planAgainst("previous");
    t.eq(afterPrev.rewrites + afterPrev.creates + afterPrev.deletes, 0,
      "re-plan vs v1 after apply is all-identical");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
