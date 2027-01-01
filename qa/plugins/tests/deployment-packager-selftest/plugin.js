"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/deployment-packager-selftest/plugin.js — the zip engine
   and the packaging operation, pinned.

   The write/verify/extract round-trip on a fixture tree, corruption
   detection, zip-slip refusal, the keep-list re-include, byte
   determinism (same tree → same sha256), and the packaging operation
   end-to-end.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var lib = require("../../tools/deployment-packager/lib.js");

module.exports = {
  name: "deployment-packager-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Packager invariants: zip round-trip, corruption, zip-slip, keep list, determinism",
  requires: ["sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var slot = slotctx.openSlot(ctx, "deployment-packager-selftest");
    var proj = path.join(slot, "proj");

    slotctx.writeFixtures(proj, {
      "qa/core/one.js": "module.exports = 1;\n",
      "qa/lib/two.css": "body { margin: 0 }\n",
      "qa/locations/backups/.gitignore": "*\n!.gitignore\n",
      "qa/locations/backups/payload.json": "{ \"runtime\": true }\n",
      "qa/locations/sandbox/20260101-000000-0001/staged-selftest/.gitignore": "*\n",
      "qa/README.md": "# fixture project\n"
    });

    /* ── The keep list: excluded tree, kept convention files ────────────── */
    var files = lib.collectPackageFiles(proj, ["qa/**"], ["qa/locations/**"],
      ["qa/locations/*/.gitignore"]);
    t.ok(files.indexOf("qa/core/one.js") !== -1, "the source tree is collected");
    t.ok(files.indexOf("qa/locations/backups/.gitignore") !== -1,
      "a keep-listed convention file ships despite the exclusion");
    t.ok(files.indexOf("qa/locations/backups/payload.json") === -1,
      "runtime payloads stay out of the package");
    t.ok(files.indexOf("qa/locations/sandbox/20260101-000000-0001/staged-selftest/.gitignore") === -1,
      "a DEEP .gitignore under an excluded tree never ships (the keep list is" +
        " the six single-level convention markers, not any-depth matches)");
    t.eq(files, files.slice().sort(), "the file list is sorted");

    /* ── Write → verify → extract round-trip ───────────────────────────── */
    var zipPath = path.join(slot, "fixture.zip");
    var written = lib.writeZipEntries(files.map(function (rel) {
      return { abs: path.join(proj, rel), rel: rel };
    }), zipPath);
    t.ok(written.entries === files.length && written.bytes > 0,
      "writeZipEntries reports entries and bytes");

    var verified = lib.verifyZip(zipPath);
    t.ok(verified.ok && verified.entries === files.length,
      "a fresh zip verifies entry-by-entry");

    var dest = path.join(slot, "out");
    var extracted = lib.extractZip(zipPath, dest);
    t.eq(extracted.entries, files.length, "extraction restores every entry");
    t.eq(fsx.sha256File(path.join(dest, "qa/core/one.js")),
      fsx.sha256File(path.join(proj, "qa/core/one.js")),
      "extracted content is byte-identical");

    /* ── Corruption detection (a byte inside the FIRST entry's payload —
       a filename-byte flip is invisible to the central-directory verify) ── */
    var corruptPath = path.join(slot, "corrupt.zip");
    var fs = require("fs");
    var buf = fs.readFileSync(zipPath);
    var first = lib.listEntries(zipPath).entries[0];
    buf[first.dataStart] = buf[first.dataStart] ^ 0xff;
    fs.writeFileSync(corruptPath, buf);
    t.eq(lib.verifyZip(corruptPath).ok, false, "byte corruption fails verification");
    var threw = false;
    try {
      lib.extractZip(corruptPath, path.join(slot, "out2"));
    } catch (e) {
      threw = true;
    }
    t.ok(threw, "extraction refuses a corrupt zip");

    /* ── Zip-slip guards ────────────────────────────────────────────────── */
    t.ok(!lib.isSafeEntryName("../evil.txt"), "traversal refused");
    t.ok(!lib.isSafeEntryName("/etc/passwd"), "absolute refused");
    t.ok(!lib.isSafeEntryName("..\\evil.txt"), "backslash refused");
    t.ok(!lib.isSafeEntryName("C:/evil.txt"), "drive letter refused");
    t.ok(lib.isSafeEntryName("sub/file.txt"), "plain relative accepted");

    /* ── Byte determinism: same tree, same archive, same hash ───────────── */
    var zip2 = path.join(slot, "fixture-2.zip");
    lib.writeZipEntries(files.map(function (rel) {
      return { abs: path.join(proj, rel), rel: rel };
    }), zip2);
    t.eq(fsx.sha256File(zipPath), fsx.sha256File(zip2),
      "fixed timestamps make the archive byte-deterministic");

    /* Touch a source file: the bytes must NOT change (time is not content). */
    var touched = path.join(proj, "qa/core/one.js");
    var st = fs.statSync(touched);
    fs.utimesSync(touched, new Date(st.atimeMs + 5000), new Date(st.mtimeMs + 5000));
    var zip3 = path.join(slot, "fixture-3.zip");
    lib.writeZipEntries(files.map(function (rel) {
      return { abs: path.join(proj, rel), rel: rel };
    }), zip3);
    t.eq(fsx.sha256File(zipPath), fsx.sha256File(zip3),
      "a source mtime change never changes the archive bytes");

    /* ── The packaging operation end-to-end ─────────────────────────────── */
    var out = path.join(slot, "package.zip");
    var result = lib.packageProject({
      root: proj, include: ["qa/**"], exclude: ["qa/locations/**"],
      keep: ["qa/locations/*/.gitignore"], output: out
    });
    t.eq(result.entries, files.length, "packageProject collects the same list");
    t.ok(result.sha256 === fsx.sha256File(out), "the reported hash is the archive's hash");
    t.eq(fsx.sha256File(out), fsx.sha256File(zipPath),
      "the packaged archive equals the deterministic one");

    var emptyThrew = false;
    try {
      lib.packageProject({ root: proj, include: ["nothing/**"], exclude: [], keep: [],
        output: path.join(slot, "empty.zip") });
    } catch (e) {
      emptyThrew = true;
    }
    t.ok(emptyThrew, "an empty package list refuses loudly");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
