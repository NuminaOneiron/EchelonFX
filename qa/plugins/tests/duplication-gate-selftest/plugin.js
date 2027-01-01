"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/duplication-gate-selftest/plugin.js — duplication, pinned.

   The fixture trio: cross-file duplicates report at the default
   threshold, internal (same-file) duplication only at the elevated
   threshold (with a body DISTINCT from the cross-file fixture so the
   finding is attributed inside the file), normalization collapses style
   differences (whitespace runs, quotes, semicolons — the operations the
   normalizer actually performs), and dup-ok on the finding's start line
   suppresses it.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");

module.exports = {
  name: "duplication-gate-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Duplication-gate invariants: cross-file vs internal thresholds, normalization, dup-ok suppression",
  requires: ["duplication-gate", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = ctx.services["duplication-gate"];
    var slot = slotctx.openSlot(ctx, "duplication-gate-selftest");

    /* Six shared inner lines for the cross-file body. */
    var HASH_INNER = [
      "    var hash = 0;",
      "    for (var i = 0; i < key.length; i++) {",
      "      hash = ((hash << 5) - hash + key.charCodeAt(i)) | 0;",
      "    }",
      "    hash = hash | 0;",
      "    return hash;"
    ].join("\n");
    var HASH_FN = "  function computeHash(key) {\n" + HASH_INNER + "\n  }";

    /* A DIFFERENT six-line body for the internal fixture: identical
       blocks inside ONE file must produce a finding attributed to that
       file — sharing the cross-file body would attribute the group's
       first window to whichever file sorts first instead. */
    var SUM_INNER = [
      "    var sum = 0;",
      "    for (var j = 0; j < key.length; j++) {",
      "      sum += key.charCodeAt(j);",
      "    }",
      "    sum = sum | 0;",
      "    return sum;"
    ].join("\n");

    var proj = path.join(slot, "proj");
    slotctx.writeFixtures(proj, {
      "dup-a.js": "\"use strict\";\n(function () {\n" + HASH_FN +
        "\n  var result = computeHash(\"test\");\n})();\n",
      "dup-b.js": "\"use strict\";\n(function () {\n  var x = 1;\n" + HASH_FN +
        "\n  var result = computeHash(\"other\");\n})();\n",
      "clean-unique.js": "\"use strict\";\n(function () {\n" +
        "  function uniqueHelper(a, b) { return a * b + 42; }\n" +
        "  var result = uniqueHelper(3, 7);\n  console.log(result);\n})();\n",
      "internal-dup.js": "\"use strict\";\n(function () {\n" +
        "  function computeSumA(key) {\n" + SUM_INNER + "\n  }\n" +
        "  function computeSumB(key) {\n" + SUM_INNER + "\n  }\n" +
        "  module.exports = { computeSumA: computeSumA, computeSumB: computeSumB };\n})();\n",
      /* Same body as dup-a, but every difference is one the normalizer
         actually performs: double whitespace runs (collapsed), single
         quotes (normalized), a dropped semicolon (stripped). */
      "norm-b.js": "\"use strict\";\n(function () {\n" +
        "  function computeHash(key) {\n" +
        "    var   hash = 0;\n" +
        "    for (var i = 0; i < key.length; i++) {\n" +
        "      hash = ((hash << 5) - hash + key.charCodeAt(i)) | 0;\n" +
        "    }\n" +
        "    hash = hash | 0\n" +
        "    return hash;\n" +
        "  }\n" +
        "  var result = computeHash('test');\n})();\n"
    });

    function scan(threshold, minInternal, include) {
      return lib.scanFiles({
        root: proj, include: include || ["**/*.js"], exclude: [],
        threshold: threshold, minInternal: minInternal, severity: "warn"
      });
    }

    var r4 = scan(4, 6);
    t.ok(r4.findings.some(function (f) { return f.file === "dup-a.js"; }),
      "cross-file duplicate reported at the first window (dup-a.js)");
    t.ok(!r4.findings.some(function (f) { return f.file === "internal-dup.js"; }),
      "internal duplication is NOT reported at the cross-file threshold");
    t.ok(!r4.findings.some(function (f) { return f.file === "clean-unique.js"; }),
      "unique files stay clean");

    var r6 = scan(6, 6);
    t.ok(r6.findings.some(function (f) { return f.file === "internal-dup.js"; }),
      "internal duplication IS reported at the elevated threshold, inside its own file");

    /* Normalization: the style-variant body still matches dup-a. Multiple
       findings may survive subsumption (the same pair matches at several
       offsets) — every one must be attributed to the first window's file. */
    var rn = scan(4, 6, ["**/dup-a.js", "**/norm-b.js"]);
    t.ok(rn.findings.length >= 1,
      "normalized style differences (whitespace runs, quotes, semicolons) still match");
    t.ok(rn.findings.every(function (f) { return f.file === "dup-a.js"; }),
      "every finding of the pair is reported at the first window's file");

    /* Suppression: the pair shares exactly one matchable window (the
       4-line body); the marker rides the finding's start line. */
    slotctx.writeFixtures(proj, {
      "sup-a.js": "\"use strict\";\n(function strictSide() {\n" +
        "  var total = 0; // dup-ok\n" +
        "  for (var i = 0; i < 4; i++) {\n" +
        "    total += i;\n" +
        "  }\n" +
        "  console.log(total);\n})();\n",
      "sup-b.js": "\"use strict\";\n(function otherSide() {\n" +
        "  var total = 0;\n" +
        "  for (var i = 0; i < 4; i++) {\n" +
        "    total += i;\n" +
        "  }\n" +
        "  return total;\n})();\n"
    });
    var rs = scan(4, 6, ["**/sup-a.js", "**/sup-b.js"]);
    t.eq(rs.findings.length, 0, "dup-ok on the finding line suppresses the finding");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
