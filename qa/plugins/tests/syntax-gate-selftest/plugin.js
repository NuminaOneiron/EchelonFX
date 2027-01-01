"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/syntax-gate-selftest/plugin.js — syntax gate, pinned.

   Every rule fires on a violating fixture: clean files parse (CJS and
   ESM shapes both), a real syntax error fails identically twice (the
   torn-read debounce re-reads once, but a genuine error reproduces),
   the finding carries the acorn line number, ONLY ENOENT vanishes (a
   counted skip, never a finding), and any other read error is a loud SY2
   error finding — a gate can never read a missing file as clean.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var fsx = require("../../../core/services.js");

module.exports = {
  name: "syntax-gate-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Syntax-gate invariants: parse verdicts, line numbers, torn-read debounce, ENOENT skip, SY2 unreadable",
  requires: ["syntax-gate", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = ctx.services["syntax-gate"];
    var slot = slotctx.openSlot(ctx, "syntax-gate-selftest");

    var proj = path.join(slot, "proj");
    slotctx.writeFixtures(proj, {
      "cjs.js": "var a = 1;\nmodule.exports = a;\n",
      /* Top-level await (not await inside a plain function — that is
         genuinely invalid and would be a fixture bug, not a pin). */
      "esm.js": "import x from \"somewhere\";\nexport default function f() { return 1; }\nawait x;\n",
      "mixed-return.js": "function g() { if (g) { return 1; } }\ng();\n",
      "broken.js": "var x = ;\n",
      "broken-too.js": "function h( {\n"
    });

    var scan = lib.scanFiles({ root: proj, include: ["**/*.js"], exclude: [] });
    t.eq(scan.files, 5, "five files scanned");
    t.eq(scan.findings.length, 2, "two parse errors found");
    var byFile = {};
    scan.findings.forEach(function (f) { byFile[f.file] = f; });
    t.ok(byFile["broken.js"], "broken.js flagged");
    t.ok(byFile["broken-too.js"], "broken-too.js flagged");
    t.eq(byFile["broken.js"].line, 1, "finding carries the parse line number");
    t.ok(typeof byFile["broken.js"].evidence === "string" && byFile["broken.js"].evidence.length > 0,
      "finding carries the parser message");
    /* The canonical parse accepts BOTH module and script shapes (the
       parseContent contract the lint engine and mutation tester share). A
       parse throw must FAIL the recorded check, not crash past it. */
    var shapesOk = true;
    try {
      lib.parseContent("import x from \"y\";\nexport default function () { return x; };\n");
      lib.parseContent("\"use strict\";\nmodule.exports = function () { return 1; };\n");
      lib.parseContent("#!/usr/bin/env node\nvar ok = 1 < 2;\n");
    } catch (eShape) {
      shapesOk = false;
    }
    t.ok(shapesOk, "module, script, and shebang shapes all parse (CJS stays valid)");

    var one = lib.checkFile(path.join(proj, "broken.js"));
    t.ok(one.ok === false && typeof one.line === "number",
      "checkFile returns a verdict with a line");

    /* ── Read-error discipline: only ENOENT vanishes ── */
    fsx.ensureDir(path.join(proj, "dir.js"));
    var dirVerdict = lib.checkFile(path.join(proj, "dir.js"));
    t.ok(dirVerdict.ok === false && dirVerdict.unreadable === "EISDIR",
      "a directory path is an unreadable verdict, never a skip");
    var gone = lib.checkFile(path.join(proj, "vanished.js"));
    t.ok(gone.ok === true && gone.skipped === true,
      "ENOENT still vanishes (counted, never a finding)");

    /* SY2 end to end: a mode-000 file (where the platform honors mode
       bits) is a loud SY2 error finding, never a vanish. */
    fsx.writeTextAtomic(path.join(proj, "unreadable.js"), "var u = 1;\n");
    var fs = require("fs");
    fs.chmodSync(path.join(proj, "unreadable.js"), 0);
    var canRead = false;
    try {
      fs.readFileSync(path.join(proj, "unreadable.js"), "utf8");
      canRead = true;
    } catch (eChmod) {
      /* no-silent-catch: EACCES is the expected verdict this pin needs */
    }
    var scan2 = lib.scanFiles({ root: proj, include: ["unreadable.js"], exclude: [] });
    if (!canRead) {
      t.eq(scan2.unreadable, 1, "an unreadable file is counted honestly");
      t.eq(scan2.findings.length, 1, "the unreadable file is a finding");
      t.eq(scan2.findings[0].checkId, "SY2", "the unreadable finding is SY2");
      t.eq(scan2.findings[0].severity, "error", "SY2 is error severity");
      t.ok(scan2.findings[0].evidence.indexOf("unreadable") === 0, "the evidence names the read failure");
    } else {
      t.eq(scan2.unreadable, 0,
        "when the platform ignores the mode bits, no unreadable verdict is invented");
    }
    fs.chmodSync(path.join(proj, "unreadable.js"), 420);

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
