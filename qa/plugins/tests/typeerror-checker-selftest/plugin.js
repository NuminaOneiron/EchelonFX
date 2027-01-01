"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/typeerror-checker-selftest/plugin.js — typeerror-checker,
   pinned.

   Every check class fires on its fixture and every clean shape stays clean:
   the T1 loop/async-closure walker (let, outside, synchronous-only and
   non-async nested-function negatives), the T4 await context (script
   files only — ES2022 top-level await is legal in a true .mjs module),
   the full T5 guard battery (guard-return, if-guard, short-circuit,
   closure fresh scope, chain protection, reassignment, coalescing, loose
   null guard, ternary, loop condition, try/catch snapshot), the T6
   safe-idiom table, the script-first/module-retry parse policy, ESM
   coverage for the rules, severities validation and the type-ok
   suppression marker.
   ───────────────────────────────────────────────────────────────────────────── */

var tassert = require("../_helpers/tassert.js");
var lib = require("../../tools/typeerror-checker/lib.js");

var SEVERITIES = { T1: "error", T4: "error", T5: "warn", T6: "info" };

function analyze(content) {
  return lib.analyzeContent({
    file: "fixture.js", content: content, severities: SEVERITIES
  });
}

module.exports = {
  name: "typeerror-checker-selftest",
  kind: "test",
  version: "1.1.0",
  description: "T1/T4/T5/T6 batteries, guard engine, parse policy, ESM coverage, type-ok suppression",
  requires: ["typeerror-checker"],
  provides: [],

  init: function () { return {}; },

  run: function () {
    var t = tassert.start();

    /* T1: the var-in-loop + async-closure walker. */
    var t1 = analyze([
      "var p = { then: function (f) { f(); } };",
      "for (var i = 0; i < 3; i++) {",
      "  var x = i;",
      "  p.then(function () {",
      "    return x;",
      "  });",
      "}"
    ].join("\n"));
    t.ok(t1.length === 1 && t1[0].checkId === "T1" && t1[0].severity === "error" &&
      t1[0].line === 5 && t1[0].symbol === "x",
      "the .then-captured loop var is one error finding with line + symbol (T1 positive)");

    t.eq(analyze([
      "var p = { then: function (f) { f(); } };",
      "for (let i = 0; i < 3; i++) {",
      "  let x = i;",
      "  p.then(function () { return x; });",
      "}"
    ].join("\n")).length, 0,
      "let bindings are per-iteration, never flagged (T1 negative)");

    t.eq(analyze([
      "var p = { then: function (f) { f(); } };",
      "var x = 1;",
      "for (var i = 0; i < 3; i++) { p.then(function () { return x; }); }"
    ].join("\n")).length, 0,
      "a var declared OUTSIDE the loop is not the loop bug (T1 negative)");

    t.eq(analyze([
      "for (var i = 0; i < 3; i++) {",
      "  var x = i;",
      "  total = x;",
      "}"
    ].join("\n")).length, 0,
      "synchronous references inside the loop are safe (T1 negative)");

    t.eq(analyze([
      "for (var i = 0; i < 3; i++) {",
      "  var x = i;",
      "  var f = function () { return x; };",
      "  run(f);",
      "}"
    ].join("\n")).length, 0,
      "a nested function that is NOT an async callback is safe (T1 negative)");

    /* T4: the await context. */
    var t4 = analyze("var g = 1;\nawait g();\n");
    t.ok(t4.length === 1 && t4[0].checkId === "T4" && t4[0].severity === "error" &&
      t4[0].line === 2 && t4[0].symbol === "await",
      "await outside any async function is flagged (T4 positive, parses via the module retry)");

    t.eq(analyze("async function f(g) { await g(); }\n" +
      "var h = async function (g) { await g(); };\n").length, 0,
      "await inside async function and async function expressions stays clean (T4 negative)");

    /* ES2022 top-level await is legal in a TRUE module — the .mjs
       extension is the harness's reliable module signal, so the same
       top-level await that fires T4 in a .js file stays clean here. */
    t.eq(lib.analyzeContent({
      file: "fixture.mjs", content: "var g = 1;\nawait g();\n", severities: SEVERITIES
    }).length, 0,
      "top-level await in a true .mjs module is legal, never flagged (T4 negative)");

    /* T5: the path-sensitive guard engine. */
    t.eq(analyze("function f(x) { var a = x?.y; return x.z; }\n").length, 1,
      "an unguarded deref after ?. in the same function fires T5 (positive)");

    var t5trap = analyze("function f(x) { return x?.a || x.b; }\n");
    t.ok(t5trap.length === 1 && t5trap[0].checkId === "T5" && t5trap[0].severity === "warn",
      "x?.a || x.b dereferences x on the nullish path — fires T5, severity from the map (positive)");

    var T5_CLEAN = [
      ["guard-return", "function f(x) { if (!x?.set) return; return x.set({}); }"],
      ["if-guard body", "function f(x) { if (x?.a) { x.b(); } }"],
      ["&& right side", "function f(x) { return x?.a && x.b; }"],
      ["nested closure fresh scope", "function f(x) { var a = x?.y; return function () { return x.z; }; }"],
      ["chain-protected", "function f(x) { return x?.a.b; }"],
      ["reassignment reset", "function f(x) { var a = x?.y; x = {}; return x.z; }"],
      ["coalescing fallback", "function f(x) { var a = x?.y; x = x || {}; return x.z; }"],
      ["loose null guard-return", "function f(x) { if (x == null) return; return x.z; }"],
      ["ternary consequent", "function f(x) { return x ? x.a : 0; }"],
      ["loop-condition guard", "function f(x) { while (x?.n) { x.step(); } }"],
      ["try/catch entry snapshot", "function f(x) { try { if (!x) return; x.a(); } catch (e) { x.b(); } }"]
    ];
    T5_CLEAN.forEach(function (row) {
      t.eq(analyze(row[1]).length, 0, row[0] + " stays clean (T5 negative)");
    });

    /* T6: the prototype attribute read + safe-idiom table. */
    var t6 = analyze('function f(C) { return !!(C && C.prototype && ' +
      'typeof C.prototype.audioWorklet === "object"); }\n');
    t.ok(t6.length === 1 && t6[0].line === 1 && t6[0].symbol === "C.prototype.audioWorklet" &&
      t6[0].checkId === "T6" && t6[0].severity === "info",
      "the audioWorklet presence-probe read fires T6 with line + symbol (positive)");

    t.eq(analyze([
      "var a = Object.prototype.hasOwnProperty.call(o, k);",
      "var b = Array.prototype.slice.call(args);",
      "var c = Array.prototype.push.apply(x, y);",
      "X.prototype.foo();",
      "X.prototype.foo = function () {};",
      "delete X.prototype.foo;",
      'var d = typeof Element.prototype.checkVisibility === "function";',
      'var e = "audioWorklet" in Ctor.prototype;'
    ].join("\n") + "\n").length, 0,
      ".call/.apply idioms, direct calls, assignments, delete, typeof probes and `in` are safe (T6 negative)");

    /* The parse policy pins. */
    t.ok(lib.parseSource("var x = 1; function f() { return x; }") !== null &&
      lib.parseSource("import.meta.url; export var y = 2;") !== null,
      "parse policy: classic scripts parse, ESM parses via the module retry");
    t.ok(lib.parseSource("function f( { return x;") === null &&
      lib.parseSource("var x = 1;\nimport x from 'y';") === null,
      "parse policy: genuine syntax errors (both modes) return null");

    /* ESM rule coverage: a module-retry file is inside every rule. */
    var esm = analyze([
      "import p from \"mod\";",
      "export function run() {",
      "  for (var i = 0; i < 3; i++) {",
      "    var x = i;",
      "    p.then(function () { return x; });",
      "  }",
      "}"
    ].join("\n"));
    t.ok(esm.length === 1 && esm[0].checkId === "T1",
      "ESM coverage: a module-retry file containing a T1 pattern still produces the T1 finding");

    /* The type-ok suppression marker. */
    t.eq(analyze([
      "var p = { then: function (f) { f(); } };",
      "for (var i = 0; i < 3; i++) {",
      "  var x = i;",
      "  p.then(function () {",
      "    return x; // type-ok: T1",
      "  });",
      "}"
    ].join("\n")).length, 0,
      "type-ok: T1 on the finding's line suppresses the T1 finding");

    /* Severities as data: validated loudly. */
    t.throws(function () { lib.normalizeSeverities({ T9: "error" }); },
      "severities validation: an unknown checkId key throws");
    t.throws(function () { lib.normalizeSeverities({ T5: "loud" }); },
      "severities validation: a severity outside error|warn|info throws");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
