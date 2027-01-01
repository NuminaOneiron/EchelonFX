"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/restore-drill/plugin.js — the backup chain, drilled.

   An end-to-end exercise of backup.restoreVersion() — "backup holds
   bytes for restore" closed the loop: the drill archives two versions
   through the REAL backup lib (never a re-implementation), restores
   each into fresh targets, byte-verifies every restored file against
   its manifest sha, proves fingerprint dedupe refuses a no-op archive,
   and proves a corrupted object store fails LOUDLY on restore (the
   corruption rides a COPY of the store — the live store is never
   poisoned).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var backupLib = require("../../tools/backup/lib.js");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");

module.exports = {
  name: "restore-drill",
  kind: "test",
  version: "1.0.0",
  description: "Restore drill: archive two versions, restore each, byte-verify, dedupe and corrupt-store refusals",
  requires: ["backup", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var slot = slotctx.openSlot(ctx, "restore-drill");
    var tree = path.join(slot, "tree");
    var store = path.join(slot, "store");
    var targets = path.join(slot, "targets");

    var V1 = { "a.txt": "alpha line one\nalpha line two\n", "b.txt": "keep me\n" };
    var V2 = {
      "a.txt": "alpha line one\nalpha line two EDITED\nalpha line three\n",
      "c.txt": "brand new\n"
    };

    /* files is the caller-derived list of rels — no re-derivation here
       (a double Object.keys of an array once turned rels into indices). */
    function archive(files) {
      return backupLib.performBackup({
        root: tree, files: files, storeDir: store, markerDir: null, keep: 10
      });
    }

    slotctx.writeFixtures(tree, V1);
    var r1 = archive(Object.keys(V1));
    t.ok(r1.changed === true && r1.version === 1, "v1 archived on first write");

    fsx.rmrf(path.join(tree, "b.txt"));
    slotctx.writeFixtures(tree, V2);
    var r2 = archive(Object.keys(V2));
    t.ok(r2.changed === true && r2.version === 2, "v2 archived after edit/delete/add");

    /* Fingerprint dedupe: an unchanged tree writes nothing. */
    var r2b = archive(Object.keys(V2));
    t.ok(r2b.changed === false && r2b.version === 2, "unchanged tree dedupes (no new version)");

    /* Restore v1 into a fresh target: every file byte-verified. */
    var idx = backupLib.loadIndex(store);
    t.ok(!idx.corrupt, "store index loads clean");
    backupLib.sortVersions(idx.versions);
    t.eq(idx.versions.length, 2, "two versions indexed");
    var m1 = backupLib.readManifest(store, idx.versions[0].name);
    var t1 = path.join(targets, "to-v1");
    var res1 = backupLib.restoreVersion({ manifest: m1, storeDir: store, destRoot: t1 });
    t.eq(res1.restored, 2, "v1 restores its two files");
    Object.keys(V1).forEach(function (rel) {
      var restored = fsx.sha256File(path.join(t1, rel));
      var direct = fsx.sha256String(V1[rel]);
      t.eq(restored, direct, "restored v1 " + rel + " matches its original bytes");
    });

    /* Restore v2 similarly. */
    var m2 = backupLib.readManifest(store, idx.versions[1].name);
    var t2 = path.join(targets, "to-v2");
    var res2 = backupLib.restoreVersion({ manifest: m2, storeDir: store, destRoot: t2 });
    t.eq(res2.restored, 2, "v2 restores its two files");
    t.eq(fsx.sha256File(path.join(t2, "a.txt")), fsx.sha256String(V2["a.txt"]),
      "restored v2 a.txt matches its original bytes");
    t.ok(!fsx.pathExists(path.join(t2, "b.txt")), "v2 target never contains the deleted b.txt");

    /* Newest is array-last (version-major order — a revert-created older
       archive can never outrank). */
    t.eq(idx.versions[idx.versions.length - 1].version, 2, "newest version is array-last");

    /* Corruption must fail LOUDLY on restore — riding a COPY of the
       store (the live store is never poisoned). */
    var storeCopy = path.join(slot, "store-copy");
    fsx.copyTree(store, storeCopy);
    var m1c = backupLib.readManifest(storeCopy, idx.versions[0].name);
    var victim = m1c.files[0];
    var victimPath = path.join(backupLib.objectsDir(storeCopy), victim.sha256);
    var buf = require("fs").readFileSync(victimPath);
    buf[buf.length - 2] = buf[buf.length - 2] ^ 0x5a;
    require("fs").writeFileSync(victimPath, buf);
    var threw = false;
    try {
      backupLib.restoreVersion({
        manifest: m1c, storeDir: storeCopy, destRoot: path.join(targets, "corrupt")
      });
    } catch (e) {
      threw = true;
    }
    t.ok(threw, "corrupted object store fails the restore loudly (never a silent green)");

    /* The LIVE store is untouched by the corruption drill. */
    var liveVerify = backupLib.verifyLatest({ storeDir: store, sampleCount: 10 });
    t.ok(liveVerify.ok, "live store still verifies clean after the drill");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
