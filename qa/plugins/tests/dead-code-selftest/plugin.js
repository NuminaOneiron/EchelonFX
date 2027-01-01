"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/dead-code-selftest/plugin.js — dead code, pinned.

   DC1 (dead export), DC2 (orphan file), DC3 (dead local function) each
   fire on their fixture and each clean shape stays clean; entry-file
   exemption and the includeTests semantics (the consumer corpus narrows,
   the checked set never does) are pinned; unknown severity keys refuse.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var lib = require("../../tools/dead-code-analyzer/lib.js");

var SEV = { DC1: "error", DC2: "warn", DC3: "info" };

function analyze(root, entryFiles, includeTests) {
  return lib.analyze({
    root: root,
    include: ["**/*.js"],
    exclude: [],
    entryFiles: entryFiles || [],
    includeTests: includeTests !== false,
    severities: SEV
  });
}

module.exports = {
  name: "dead-code-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Dead-code invariants: DC1/DC2/DC3 tiers, entry exemption, includeTests semantics",
  requires: ["dead-code-analyzer", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var slot = slotctx.openSlot(ctx, "dead-code-selftest");
    var proj = path.join(slot, "proj");

    slotctx.writeFixtures(proj, {
      "lib/used.js": "exports.consumed = function () { return 1; };\n",
      "lib/dead-exports.js": "exports.unused = function () { return 2; };\n" +
        "exports.alsoUnused = function () { return 3; };\n",
      /* ref-ok: import — fixture content, staged into a sandbox slot at run time */
      "app/main.js": "var u = require(\"../lib/used\");\nu.consumed();\n",
      "orphan/lonely.js": "module.exports = { nothing: true };\n",
      /* local.js: a dead local function (neverCalled) and a live one
         (helper) — ref-ok: path (staged below, never in this tree) */
      "local.js": [
        "function neverCalled() { return 1; }",
        "module.exports = { called: function () { return helper(); } };",
        "function helper() { return 9; }"
      ].join("\n") + "\n",
      "self-use.js": "exports.ownOnly = function () { return ownOnly(); };\n"
    });

    var res = analyze(proj);
    var dc1 = res.findings.filter(function (f) { return f.checkId === "DC1"; });
    var dc2 = res.findings.filter(function (f) { return f.checkId === "DC2"; });
    var dc3 = res.findings.filter(function (f) { return f.checkId === "DC3"; });

    t.ok(dc1.some(function (f) {
      return f.file === "lib/dead-exports.js" && f.evidence.indexOf("unused") !== -1;
    }), "an export referenced nowhere is DC1");
    t.ok(dc1.some(function (f) {
      return f.file === "lib/dead-exports.js" && f.evidence.indexOf("alsoUnused") !== -1;
    }), "every dead export in a file surfaces separately");
    t.ok(dc1.some(function (f) {
      return f.file === "self-use.js" && f.evidence.indexOf("ownOnly") !== -1;
    }), "an export referenced only by its own file is DC1 (the module boundary is the point)");
    t.eq(dc1.filter(function (f) { return f.file === "lib/used.js"; }).length, 0,
      "a consumed export is clean");

    t.ok(dc2.some(function (f) { return f.file === "orphan/lonely.js"; }),
      "a file nothing requires and no entry matches is DC2");
    t.ok(dc2.some(function (f) { return f.file === "app/main.js"; }),
      "an unconsumed root file is an orphan too (nothing requires it)");
    var entryRun = analyze(proj, ["app/**"]);
    t.eq(entryRun.findings.filter(function (f) {
      return f.checkId === "DC2" && f.file === "app/main.js";
    }).length, 0, "an entry-matched file is never an orphan");
    t.eq(dc2.filter(function (f) { return f.file === "lib/used.js"; }).length, 0,
      "a required file is not an orphan");

    t.ok(dc3.some(function (f) {
      return f.file === "local.js" && f.evidence.indexOf("neverCalled") !== -1;
    }), "a top-level function called nowhere is DC3");
    t.eq(dc3.filter(function (f) { return f.evidence.indexOf("helper") !== -1; }).length, 0,
      "a local helper that IS called is not DC3");
    t.eq(dc3[0] && dc3[0].severity, "info", "the dead local function carries info severity (DC3)");

    /* Entry-file exemption: the same dead export inside an entry is exempt. */
    var exempt = analyze(proj, ["lib/**"]);
    t.eq(exempt.findings.filter(function (f) {
      return f.checkId === "DC1" && f.file === "lib/dead-exports.js";
    }).length, 0, "entry-globbed files are exempt from DC1");

    /* includeTests=false: a test file's usage stops counting. */
    slotctx.writeFixtures(proj, {
      "lib/test-consumed.js": "exports.onlyTestsUse = 1;\n",
      /* ref-ok: import — fixture content, staged into a sandbox slot at run time */
      "tests/consumer.test.js": 'var tc = require("../lib/test-consumed");\nvoid tc.onlyTestsUse;\n',
      "tests/dead-in-test.test.js": "exports.deadInTestExport = function () {};\n"
    });
    var withTests = analyze(proj);
    t.eq(withTests.findings.filter(function (f) {
      return f.checkId === "DC1" && f.evidence.indexOf("onlyTestsUse") !== -1;
    }).length, 0, "test files count as consumers by default");
    t.ok(withTests.findings.some(function (f) {
      return f.checkId === "DC1" && f.file === "tests/dead-in-test.test.js";
    }), "a test file's own dead export is checked (includeTests on)");
    var noTests = analyze(proj, [], false);
    t.ok(noTests.findings.some(function (f) {
      return f.checkId === "DC1" && f.evidence.indexOf("onlyTestsUse") !== -1;
    }), "with includeTests off, test-only usage is dead");
    t.ok(noTests.findings.some(function (f) {
      return f.checkId === "DC1" && f.file === "tests/dead-in-test.test.js" &&
        f.evidence.indexOf("deadInTestExport") !== -1;
    }), "includeTests off still CHECKS test files (the corpus narrows, the checked set never does)");

    /* Data-shaped severities refuse unknown keys loudly (a typo cannot
       silently disable a tier — the encoding-gate precedent). The probe
       carries VALID values for all three known keys, so only the unknown
       key can refuse. */
    t.throws(function () {
      lib.analyze({ root: proj, include: ["**/*.js"], exclude: [], entryFiles: [],
        severities: { DC1: "error", DC2: "warn", DC3: "info", DC4: "warn" } });
    }, "an unknown severity key refuses loudly");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
