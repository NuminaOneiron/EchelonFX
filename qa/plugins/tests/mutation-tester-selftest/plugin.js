"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/mutation-tester-selftest/plugin.js — the operator table + a
   real end-to-end campaign, pinned.

   The lib is loaded directly (the tool ships disabled — a campaign is
   expensive by design). The campaign here is deliberately small: one
   target file with one covered operator (a kill) and one uncovered
   operator (a survivor), executed through the REAL kill-suite contract
   (the mutant's path rides the QA_MUTANT env var into a project suite
   that must exit non-zero on mutated code).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var mutLib = require("../../tools/mutation-tester/lib.js");
var syntaxLib = require("../../tools/syntax-gate/lib.js");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");

module.exports = {
  name: "mutation-tester-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Mutation invariants: operator table, string-literal fence, mutants, kill/survive campaign",
  requires: ["syntax-gate", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = mutLib;
    var slot = slotctx.openSlot(ctx, "mutation-tester-selftest");
    var proj = path.join(slot, "proj");

    /* Site collection: the string-literal fence and exact spans. */
    var code = [
      "\"use strict\";",
      "function cmp(a, b) { return a < b; }",
      "function flag(x) { return !x; }",
      "function both(x, y) { return x && y; }",
      "function either(x, y) { return x || y; }",
      "function strict(x) { return x === 1; }",
      "function sorted(a, b) { return a > b; }",
      "function cmpText(a, b) { return a < b; }",
      "module.exports = { cmp: cmp, flag: flag, both: both, ",
      "  either: either, strict: strict, sorted: sorted, cmpText: cmpText };"
    ].join("\n");
    var sites = lib.collectSites(code, lib.DEFAULT_OPERATORS);
    var kinds = {};
    sites.forEach(function (s) { kinds[s.kind] = (kinds[s.kind] || 0) + 1; });
    t.eq(kinds.lt, 2, "two lt sites (cmp and cmpText — neither has string-literal operands)");
    t.eq(kinds.gt, 1, "one gt site (sorted)");
    t.ok((kinds.and || 0) === 1 && (kinds.or || 0) === 1 && (kinds.not || 0) === 1 && (kinds.eq || 0) === 1,
      "and/or/not/eq sites collected");

    /* The string-literal fence: a relational flip is skipped when an
       operand is a string literal. */
    var fencedCode = "function ltStr(a, b) { return \"x\" < a; }\n";
    t.eq(lib.collectSites(fencedCode, lib.DEFAULT_OPERATORS).length, 0,
      "a relational flip is skipped when an operand is a string literal");

    /* Mutant generation is an exact span replacement: the expectation is
       a LITERAL (the operator token flips to the table's "to" and nothing
       else moves) — not a recomputation of the same slice arithmetic the
       lib runs, which could only fail against a behavior mirror. */
    var site = sites[0];
    var mutant = lib.generateMutant(code, site);
    var mutantLines = mutant.split("\n");
    t.eq(mutantLines[1], "function cmp(a, b) { return a <= b; }",
      "generateMutant flips exactly the operator token (lt -> <=)");
    t.eq(mutantLines.length, code.split("\n").length,
      "the mutant keeps the line count (span = one token, not lines)");
    t.ok(mutant !== code, "the mutant differs from the original");

    /* Every mutant must PARSE — a mutant that is a syntax error is killed
       by the engine, not by the suite, and proves nothing about test
       coverage (the operator span, never the operand expression, is what
       changes). */
    var unparsed = [];
    sites.forEach(function (s) {
      try {
        syntaxLib.parseContent(lib.generateMutant(code, s));
      } catch (e) {
        unparsed.push(s.kind + ": " + e.message);
      }
    });
    t.eq(unparsed.length, 0, "every generated mutant parses (span = operator token, not operand)" +
      (unparsed.length ? " — first: " + unparsed[0] : ""));

    /* End-to-end campaign: a covered operator dies, an uncovered one
       survives. The kill-suite reads the mutant from QA_MUTANT. */
    slotctx.writeFixtures(proj, {
      "target.js": code + "\n",
      "kill-suite.js": [
        "\"use strict\";",
        "var m = require(process.env.QA_MUTANT);",
        "/* Covered semantics: cmp must be a strict less-than. */",
        "if (m.cmp(2, 2) !== false) process.exit(1);",
        "if (m.cmp(1, 2) !== true) process.exit(1);",
        "/* Uncovered: flag/both/either/strict/sorted/cmpText are never asserted,",
        "   so their mutants survive by construction — pinned below. */",
        "process.exit(0);"
      ].join("\n")
    });
    var res = lib.runCampaign({
      root: proj,
      files: ["target.js"],
      operators: lib.DEFAULT_OPERATORS,
      maxMutants: 0,
      sandboxDir: path.join(slot, "mutants"),
      suite: { entry: "kill-suite.js", timeoutMs: 30000, engine: process.execPath },
      mutantEnv: "QA_MUTANT"
    });
    t.ok(res.attempts === sites.length, "every site became an attempt");
    t.ok(res.killed >= 1, "the covered cmp lt mutant is killed (the suite asserts cmp semantics)");
    t.ok(res.survivors.length >= 1, "uncovered operators survive (the suite never asserts them)");
    t.ok(res.survivors.every(function (s) { return s.file === "target.js" && s.line > 0; }),
      "survivors carry file and line");
    t.ok(res.errored === 0, "no kill-attempt errors in the fixture campaign");

    /* The kill is SEMANTIC, not syntactic: with operator spans fixed, the
       cmp lt mutant parses and the suite must reject it on behavior. */
    var cmpSite = sites.filter(function (s) { return s.kind === "lt"; })[0];
    var cmpMutant = lib.generateMutant(code, cmpSite);
    t.ok(cmpMutant.indexOf("a <= b") !== -1,
      "the lt mutant flips the operator in place (a <= b), not the span");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
