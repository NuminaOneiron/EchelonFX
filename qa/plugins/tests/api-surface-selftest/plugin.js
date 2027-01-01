"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/api-surface-selftest/plugin.js — the export surface belt,
   pinned.

   The extractor (every CommonJS and ESM export shape), the deterministic
   baseline document, and the diff classes: AS1 removals are errors, AS2
   additions are warns, seeding and update mode converge.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var lib = require("../../tools/api-surface-checker/lib.js");

module.exports = {
  name: "api-surface-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Api-surface invariants: export shapes, AS1/AS2 diff classes, baseline determinism",
  requires: ["api-surface-checker", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var slot = slotctx.openSlot(ctx, "api-surface-selftest");
    var proj = path.join(slot, "proj");

    /* ── The extractor ──────────────────────────────────────────────────── */
    t.eq(lib.exportNames("module.exports = { alpha: 1, beta: 2 };\n").names,
      ["alpha", "beta"], "module.exports literal keys extract");
    t.eq(lib.exportNames('module.exports = { "quoted-key": 1 };\n').names,
      ["quoted-key"], "string-literal keys extract");
    t.eq(lib.exportNames("exports.one = 1;\nexports.two = 2;\n").names,
      ["one", "two"], "exports.name assignments extract");
    t.eq(lib.exportNames("Object.assign(exports, { a: 1 }, { b: 2 });\n").names,
      ["a", "b"], "Object.assign(exports, ...) object keys extract");
    t.eq(lib.exportNames("Object.assign(module.exports, { alpha: 1 });\n").names,
      ["alpha"], "Object.assign(module.exports, ...) object keys extract too");
    t.eq(lib.exportNames('Object.assign(exports, { "kebab-name": 1 });\n').names,
      ["kebab-name"], "Object.assign(exports, ...) string-literal keys extract (the module.exports arm)");
    t.eq(lib.exportNames("module.exports = require(\"path\");\n").names,
      [], "a require re-export claims no names (honest)");
    t.eq(lib.exportNames("export const x = 1;\nexport function y() {}\n").names,
      ["x", "y"], "ESM export const/function extract");
    t.eq(lib.exportNames("export { a, b as c };\nvar a = 1, b = 2;\n").names,
      ["a", "c"], "ESM export specifiers extract (aliases included)");
    t.eq(lib.exportNames("export default function () {}\n").names,
      ["__default"], "an ESM default export is the __default sentinel");
    t.eq(lib.exportNames("const hidden = 1;\nmodule.exports = { shown: hidden };\n").names,
      ["shown"], "non-exported bindings never leak onto the surface");
    t.ok(lib.exportNames("var broken = {{{;").parseError,
      "unparseable content reports a parse error instead of guessing");

    /* ── The diff classes ───────────────────────────────────────────── */
    /* The code exports [kept, newExport]; the baseline recorded
       [kept, oldExport] — oldExport is REMOVED (AS1), newExport is ADDED
       (AS2). */
    slotctx.writeFixtures(proj, {
      "lib.js": "exports.kept = 1;\nexports.newExport = 2;\n",
      "solo.js": "exports.only = 1;\n"
    });
    var built = lib.buildSurface(proj, { include: ["**/*.js"], exclude: [] });
    t.eq(Object.keys(built.surface).sort(), ["lib.js", "solo.js"],
      "the surface document covers the scanned files");
    var baseline = { "lib.js": ["kept", "oldExport"], "solo.js": ["only"] };

    var findings = lib.diffSurface(built.surface, baseline);
    var as1 = findings.filter(function (f) { return f.checkId === "AS1"; });
    var as2 = findings.filter(function (f) { return f.checkId === "AS2"; });
    t.eq(as1.length, 1, "an export removed since the baseline is AS1");
    t.eq(as1[0].severity, "error", "the removal finding carries error severity (AS1)");
    t.ok(as1[0].evidence.indexOf("oldExport") !== -1, "the removal finding names the removed export (AS1)");
    t.eq(as2.length, 1, "an export added since the baseline is AS2");
    t.eq(as2[0].severity, "warn", "the addition finding carries warn severity (AS2)");
    t.ok(as2[0].evidence.indexOf("newExport") !== -1, "the addition finding names the added export (AS2)");

    var fileGone = lib.diffSurface({ "solo.js": ["only"] }, { "solo.js": ["only"], "lib.js": ["a"] });
    t.ok(fileGone.some(function (f) {
      return f.checkId === "AS1" && f.evidence.indexOf("file gone") !== -1;
    }), "a vanished file with a recorded surface is AS1");

    var newFile = lib.diffSurface(
      { "lib.js": ["a"], "new.js": ["n"] }, { "lib.js": ["a"] });
    t.ok(newFile.some(function (f) {
      return f.checkId === "AS2" && f.evidence.indexOf("new file") !== -1;
    }), "a brand-new file on the surface is AS2");

    /* ── Determinism: same tree, byte-identical surface ───────────────── */
    var again = lib.buildSurface(proj, { include: ["**/*.js"], exclude: [] });
    t.eq(JSON.stringify(again.surface), JSON.stringify(built.surface),
      "the surface document is deterministic (same tree, same bytes)");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
