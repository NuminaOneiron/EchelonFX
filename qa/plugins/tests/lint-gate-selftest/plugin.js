"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/lint-gate-selftest/plugin.js — lint engine, pinned.

   Every implemented rule fires on a violating fixture and stays silent
   on a clean one; scope semantics hold (hoisting, closures, params,
   ignored patterns, shorthand object keys never double-report); unknown
   rule ids are refused loudly; the ASI (semi) rule reports the exact
   statement lines the parser flagged.
   ───────────────────────────────────────────────────────────────────────────── */

var tassert = require("../_helpers/tassert.js");

module.exports = {
  name: "lint-gate-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Lint-engine invariants: all 8 rules, scope hoisting, ignore patterns, ASI, loud refusals",
  requires: ["lint-gate"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = ctx.services["lint-gate"];

    var RULES = lib.normalizeRules({
      "no-debugger": "error",
      "no-undef": "error",
      "no-unused-vars": ["warn", { argsIgnorePattern: "^_" }],
      "no-redeclare": "warn",
      eqeqeq: ["warn", { null: "ignore" }],
      "no-console": ["warn", { allow: ["warn", "error"] }],
      semi: "warn",
      "no-trailing-spaces": "warn"
    });
    var GLOBALS = lib.normalizeGlobals([
      "require", "module", "exports", "process", "console", "__dirname",
      "__filename", "global", "Buffer"
    ]);

    function lint(content) {
      return lib.lintContent({ content: content, rules: RULES, globals: GLOBALS, file: "t.js" });
    }
    var clean = lint([
      "\"use strict\";",
      "(function () {",
      "  var x = 1;",
      "  var y = x === 1 ? 2 : 3;",
      "  console.warn(\"y=\" + y);",
      "})();"
    ].join("\n"));
    t.eq(clean.length, 0, "the origin clean fixture produces zero findings");

    var all = lint([
      "\"use strict\";",
      "var used = 1;",
      "var unusedVar = 2;",
      "function f(a, _ignored, usedArg) { return a === used + usedArg; }",
      "f(1, 2, 3);",
      "var undefHit = someUnknown + 1;",
      "if (used == 1) { console.log(used); }",
      "console.warn(\"allowed\");",
      "var noSemi = 1",
      "var after = 2;",
      "function g() { var q = 1; var q = 2; return q; }",
      "g();",
      "var redeclared = 1;",
      "var redeclared = 2;",
      "var trailing = 1;   ",
      "function d() { debugger; }",
      "d();"
    ].join("\n"));
    var got = {};
    all.forEach(function (f) { got[f.checkId] = got[f.checkId] || []; got[f.checkId].push(f); });

    t.ok(got["no-debugger"] && got["no-debugger"].length === 1, "no-debugger fires");
    t.ok(got["no-undef"] && got["no-undef"].length === 1, "no-undef fires exactly once (someUnknown)");
    t.ok(got["no-unused-vars"] && got["no-unused-vars"].some(function (f) {
      return /unusedVar/.test(f.evidence);
    }), "no-unused-vars fires for unusedVar");
    t.ok(!(got["no-unused-vars"] || []).some(function (f) {
      return /_ignored/.test(f.evidence);
    }), "argsIgnorePattern ^_ suppresses _ignored params");
    t.ok(!(got["no-unused-vars"] || []).some(function (f) {
      return /usedArg/.test(f.evidence);
    }), "used params are not unused");
    t.ok(got.eqeqeq && got.eqeqeq.length === 1, "eqeqeq fires for == (null-ignore narrows it)");
    t.ok(got["no-console"] && got["no-console"].length === 1,
      "no-console fires only for console.log (warn/error allowed)");
    t.ok(got.semi && got.semi.length === 1 && got.semi[0].line === 9, "semi fires at the exact ASI line");
    t.ok(got["no-redeclare"] && got["no-redeclare"].length === 2,
      "no-redeclare fires for q and redeclared (at the second site)");
    t.ok((got["no-redeclare"] || []).every(function (f) {
      return f.line === 11 || f.line === 14;
    }), "no-redeclare reports at the newest declaration site (q inline at 11, redeclared at 14)");
    t.ok(got["no-trailing-spaces"] && got["no-trailing-spaces"].length === 1 &&
      got["no-trailing-spaces"][0].line === 15, "no-trailing-spaces fires at its line");

    /* Scope semantics: hoisting and closures. */
    var hoist = lint([
      "\"use strict\";",
      "function outer() {",
      "  inner();",
      "  function inner() { return 1; }",
      "  var late = 2;",
      "  return late + inner();",
      "}",
      "outer();"
    ].join("\n"));
    t.eq(hoist.filter(function (f) { return f.checkId === "no-undef"; }).length, 0,
      "hoisted function and var references are not no-undef findings");

    var closure = lint([
      "\"use strict\";",
      "var visible = 1;",
      "function a() {",
      "  return function b() { return visible; };",
      "}",
      "a()();"
    ].join("\n"));
    t.eq(closure.length, 0, "closure references resolve through parent scopes");

    var nullIgnore = lint("\"use strict\";\nif (used == null) { used = 1; }\nvar used;\n");
    t.eq(nullIgnore.filter(function (f) { return f.checkId === "eqeqeq"; }).length, 0,
      "eqeqeq null:ignore skips == null");

    /* Shorthand object expressions: { a } materializes key and value
       Identifier twins at one span — exactly ONE no-undef finding for the
       value (the key is not a reference; the old engine double-reported). */
    var shorthand = lint("\"use strict\";\nvar o = { shorthandUndef };\nmodule.exports = o;\n");
    t.eq(shorthand.filter(function (f) { return f.checkId === "no-undef"; }).length, 1,
      "a shorthand { name } with an undefined name is exactly one no-undef finding");
    var explicit = lint("\"use strict\";\nvar o = { key: explicitUndef };\nmodule.exports = o;\n");
    t.eq(explicit.filter(function (f) { return f.checkId === "no-undef"; }).length, 1,
      "the control { key: name } shape is one no-undef finding too");

    /* Unknown rule ids are refused loudly. */
    var threw = false;
    try {
      lib.normalizeRules({ "made-up-rule": "error" });
    } catch (e) {
      threw = true;
    }
    t.ok(threw, "unknown rule ids are refused loudly");

    /* Parse failure inside the engine is an error finding, never green. */
    var broken = lib.lintContent({ content: "var x = ;", rules: RULES, globals: GLOBALS, file: "b.js" });
    t.ok(broken.length === 1 && broken[0].checkId === "PARSE", "a parse failure is a PARSE finding");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
