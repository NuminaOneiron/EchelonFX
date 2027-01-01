"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/backup-selftest/plugin.js — backup semantics, pinned.

   Exercises the REAL backup lib against a fixture project staged inside an
   isolated sandbox slot: sorted collection, fingerprint dedupe, byte
   verification, version axis from the tree marker, retention eviction,
   restore round-trip, the revert trap (an older marker must BLOCK), and
   the protection-scope wiring from the plugin's config keys.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var fsx = require("../../../core/services.js");

module.exports = {
  name: "backup-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Backup invariants: dedupe, verification, retention, restore, revert refusal, scope wiring",
  requires: ["backup", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = ctx.services.backup;
    var slot = slotctx.openSlot(ctx, "backup-selftest");

    var proj = path.join(slot, "proj");
    fsx.ensureDir(path.join(proj, "sub"));
    fsx.writeTextAtomic(path.join(proj, "a.js"), "var a = 1;\n");
    fsx.writeTextAtomic(path.join(proj, "sub", "b.js"), "var b = 2;\n");
    var store = path.join(slot, "store");
    fsx.ensureDir(store);

    function backupProj(markerDir, keep) {
      var files = lib.collectFiles({ root: proj, include: ["**/*.js"], exclude: [] });
      return lib.performBackup({
        root: proj, files: files, storeDir: store,
        markerDir: markerDir || null, keep: keep || 25
      });
    }

    var files = lib.collectFiles({ root: proj, include: ["**/*.js"], exclude: [] });
    t.eq(files, ["a.js", "sub/b.js"], "collectFiles is sorted");

    var r1 = backupProj();
    t.ok(r1.changed && r1.version === 1, "first backup archives v1");
    t.eq(r1.newObjects, 2, "two new objects written");

    var r2 = backupProj();
    t.ok(!r2.changed && r2.version === 1, "unchanged tree dedupes (fingerprint match)");

    fsx.writeTextAtomic(path.join(proj, "a.js"), "var a = 2;\n");
    var r3 = backupProj();
    t.ok(r3.changed && r3.version === 2 && r3.newObjects === 1, "changed tree archives v2 with one new object");

    fsx.writeTextAtomic(path.join(proj, "a.js"), "var a = 3;\n");
    var r4 = backupProj(null, 2);
    t.ok(r4.changed && r4.evicted.length === 1, "retention evicts beyond keep");
    t.eq(lib.loadIndex(store).versions.length, 2, "index capped at keep");

    /* Version axis follows the tree marker (naming is the markerPattern
       data — the shipped default "vN" applies when none is passed). */
    var markerDir = path.join(slot, "marker");
    fsx.ensureDir(markerDir);
    fsx.writeTextAtomic(path.join(markerDir, "v5"), "");
    fsx.writeTextAtomic(path.join(proj, "a.js"), "var a = 4;\n");
    var r5 = backupProj(markerDir);
    t.ok(r5.changed && r5.version === 5, "version axis follows the tree marker");

    /* Restore round-trip: bytes that come back are the bytes archived. */
    var idx = lib.loadIndex(store);
    var latestName = idx.versions[idx.versions.length - 1].name;
    var manifest = lib.readManifest(store, latestName);
    var dest = path.join(slot, "restore");
    fsx.ensureDir(dest);
    var rr = lib.restoreVersion({ manifest: manifest, storeDir: store, destRoot: dest });
    t.eq(rr.restored, 2, "restore round-trips all files");
    t.eq(fs.readFileSync(path.join(dest, "a.js"), "utf8"), "var a = 4;\n", "restored bytes match exactly");

    /* Manifest-path containment: manifest entries are untrusted data. A
       crafted {"path": "../outside/x"} refuses loudly naming the entry and
       writes NOTHING outside the tree; absolute, drive-letter, and
       backslash forms refuse the same way. */
    var crafted = {
      format: 1, version: 999, createdAt: "1970-01-01T00:00:00.000Z", fingerprint: "crafted",
      files: [{ path: "../outside/escape.js", sha256: "deadbeef" }]
    };
    var escapeError = null;
    try {
      lib.restoreVersion({ manifest: crafted, storeDir: store, destRoot: dest });
    } catch (e) {
      escapeError = e;
    }
    t.ok(escapeError !== null, "a .. manifest entry refuses the restore");
    t.ok(escapeError !== null && escapeError.message.indexOf("../outside/escape.js") !== -1,
      "the refusal names the offending entry");
    t.ok(!fsx.pathExists(path.join(slot, "outside", "escape.js")),
      "nothing was written outside the destination tree");
    t.throws(function () {
      lib.restoreVersion({
        manifest: { format: 1, files: [{ path: "/abs/escape.js", sha256: "x" }] },
        storeDir: store, destRoot: dest
      });
    }, "an absolute manifest entry refuses");
    t.throws(function () {
      lib.restoreVersion({
        manifest: { format: 1, files: [{ path: "C:\\escape.js", sha256: "x" }] },
        storeDir: store, destRoot: dest
      });
    }, "a drive-letter manifest entry refuses");

    /* The revert trap: an older marker must block, not lie. */
    fs.renameSync(path.join(markerDir, "v5"), path.join(markerDir, "v2"));
    fsx.writeTextAtomic(path.join(proj, "a.js"), "var a = 5;\n");
    var r6 = backupProj(markerDir);
    t.ok(r6.blocked && /reverted/.test(r6.reason), "reverted tree (older marker) is blocked");

    var v = lib.verifyLatest({ storeDir: store, sampleCount: 10 });
    t.ok(v.ok && v.version === 5, "verifyLatest samples the newest version clean");

    /* The protection scope: the harness folder is guaranteed protected
       content, and self-ignoring directories (one that directly contains a
       .gitignore) never enter the archive. */
    var scopeProj = path.join(slot, "scope-proj");
    fsx.ensureDir(path.join(scopeProj, "src"));
    fsx.ensureDir(path.join(scopeProj, "qa", "core"));
    fsx.ensureDir(path.join(scopeProj, "cache"));
    fsx.writeTextAtomic(path.join(scopeProj, "src", "app.js"), "var app = 1;\n");
    fsx.writeTextAtomic(path.join(scopeProj, "qa", "core", "harness.js"), "var harness = 1;\n");
    fsx.writeTextAtomic(path.join(scopeProj, "root.txt"), "root file\n");
    fsx.writeTextAtomic(path.join(scopeProj, ".gitignore"), "cache/\n");
    fsx.writeTextAtomic(path.join(scopeProj, "cache", ".gitignore"), "*\n!.gitignore\n");
    fsx.writeTextAtomic(path.join(scopeProj, "cache", "artifact.txt"), "generated\n");

    t.eq(
      lib.qaIncludeGlob({ projectRoot: scopeProj, qaRoot: path.join(scopeProj, "qa") }),
      "qa/**",
      "qaIncludeGlob: in-tree harness folder resolves to its glob"
    );
    t.eq(
      lib.qaIncludeGlob({ projectRoot: scopeProj, qaRoot: path.join(slot, "outside-qa") }),
      null,
      "qaIncludeGlob: out-of-tree harness folder resolves to null"
    );
    t.eq(
      lib.gitignoredDirExclusions({ root: scopeProj, include: ["**"], exclude: [] }),
      ["cache/**"],
      "gitignoredDirExclusions: one glob per self-ignoring dir, root .gitignore exempt"
    );

    var narrowed = lib.protectionScope({
      projectRoot: scopeProj,
      qaRoot: path.join(scopeProj, "qa"),
      include: ["src/**"],
      exclude: [],
      includeQa: true,
      excludeGitignoredDirs: true
    });
    t.ok(narrowed.include.indexOf("qa/**") !== -1, "protectionScope: narrowed universe still guarantees the qa folder");
    t.ok(narrowed.exclude.indexOf("cache/**") !== -1, "protectionScope: self-ignoring dir is excluded");
    t.eq(
      lib.collectFiles({ root: scopeProj, include: narrowed.include, exclude: narrowed.exclude }),
      ["qa/core/harness.js", "src/app.js"],
      "narrowed scope collects exactly src plus the guaranteed qa folder"
    );

    var wide = lib.protectionScope({
      projectRoot: scopeProj,
      qaRoot: path.join(scopeProj, "qa"),
      include: ["**"],
      exclude: [],
      includeQa: true,
      excludeGitignoredDirs: true
    });
    var wideFiles = lib.collectFiles({ root: scopeProj, include: wide.include, exclude: wide.exclude });
    t.eq(
      wideFiles,
      [".gitignore", "qa/core/harness.js", "root.txt", "src/app.js"],
      "wide scope keeps the root .gitignore as content, drops only the self-ignoring dir"
    );

    var off = lib.protectionScope({
      projectRoot: scopeProj,
      qaRoot: path.join(scopeProj, "qa"),
      include: ["src/**"],
      exclude: [],
      includeQa: false,
      excludeGitignoredDirs: false
    });
    t.eq(off.include, ["src/**"], "includeQa false drops the harness guarantee");
    t.eq(off.exclude, [], "excludeGitignoreDirs false keeps self-ignoring dirs in scope");

    var defaults = lib.protectionScope({
      projectRoot: scopeProj,
      qaRoot: path.join(scopeProj, "qa"),
      include: ["src/**"],
      exclude: []
    });
    t.ok(
      defaults.include.indexOf("qa/**") !== -1 && defaults.exclude.indexOf("cache/**") !== -1,
      "unspecified flags default to both guarantees on"
    );

    /* The plugin-level WIRING pin (the silent-catch run-top precedent):
       the config key the CLI flag writes is excludeGitignoreDirs, the lib
       parameter is excludeGitignoredDirs — a mistyped read once made the
       --no-exclude-gitignore-dirs flag dead. Drives the plugin's init
       directly with the config key and asserts the scope follows. */
    var backupPlugin = require("../../tools/backup/plugin.js");
    var wired = backupPlugin.init({
      config: {
        include: ["**"], exclude: [], includeQa: false,
        excludeGitignoreDirs: false, retention: 25, verifySampleCount: 3
      },
      paths: {
        projectRoot: scopeProj,
        qaRoot: path.join(scopeProj, "qa"),
        locations: { backups: path.join(slot, "wiring-store") }
      }
    }).service;
    t.eq(wired.scope.exclude, [],
      "plugin init wires the config key: the flag off keeps self-ignoring dirs in scope");
    t.ok(
      lib.collectFiles({ root: scopeProj, include: wired.scope.include, exclude: wired.scope.exclude })
        .indexOf("cache/artifact.txt") !== -1,
      "the off flag reaches the collected file set (cache/artifact.txt is collectable)"
    );

    /* End to end: the archive manifest holds exactly the scoped files — no
       self-ignoring dir entries, root .gitignore included. */
    var scopeStore = path.join(slot, "scope-store");
    fsx.ensureDir(scopeStore);
    var rb = lib.performBackup({
      root: scopeProj, files: wideFiles, storeDir: scopeStore, markerDir: null, keep: 25
    });
    t.ok(rb.changed && rb.version === 1, "scoped backup archives v1");
    var rm = lib.readManifest(scopeStore, "v1");
    t.eq(rm.files.length, 4, "archive manifest holds exactly the scoped files");
    t.ok(
      rm.files.every(function (e) { return e.path.indexOf("cache/") !== 0; }),
      "archive manifest contains no self-ignoring dir entries"
    );

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
