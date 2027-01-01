"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/style-consistency-checker-selftest/plugin.js —
   style-consistency, pinned.

   Every check class fires on its inline vector and every clean shape
   stays clean: the code-view route (snake_case words inside strings and
   comments never fire), the ratio semantics (a deliberate modern file is
   not a leak), the false-positive guards (property access, RHS,
   the use_strict exception), and the style-ok suppression windows.
   ───────────────────────────────────────────────────────────────────────────── */

var tassert = require("../_helpers/tassert.js");
var lib = require("../../tools/style-consistency-checker/lib.js");

function analyze(content, severities) {
  return lib.analyzeContent({
    file: "fixture.js", content: content,
    esMixRatio: 0.2,
    namingExceptions: ["use_strict"],
    severities: severities || { S1: "warn", S2: "info", S4: "warn" }
  });
}

/* The S1 leak shape: a dozen var lines with one stray let line. */
function varLeakFile(prefix) {
  var lines = prefix ? prefix.slice() : [];
  for (var i = 0; i < 12; i++) lines.push("var v" + i + " = " + i + ";");
  lines.push("let stray = 1;");
  return lines.join("\n") + "\n";
}

/* A var file whose line 3 declares a snake_case name (S1 and S4 at once). */
function mixedFile() {
  var lines = [];
  for (var i = 0; i < 12; i++) {
    lines.push(i === 2 ? "var user_count = " + i + ";" : "var keep" + i + " = " + i + ";");
  }
  lines.push("let stray = 1;");
  return lines.join("\n") + "\n";
}

function hasId(findings, checkId) {
  return findings.some(function (f) { return f.checkId === checkId; });
}

module.exports = {
  name: "style-consistency-checker-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Style-consistency invariants: S1 ratio, S2 mix, S4 guards, code view, style-ok windows",
  requires: ["style-consistency-checker"],
  provides: [],

  init: function () { return {}; },

  run: function () {
    var t = tassert.start();

    t.eq(analyze("var a = 1;\nvar b = 2;\nfunction add(x, y) { return x + y; }\n").length, 0,
      "a clean ES5 var file stays 0 findings");

    var s1 = analyze(varLeakFile());
    t.eq(s1.length, 1, "a var file with one stray let is exactly one finding");
    t.ok(s1[0].checkId === "S1" && s1[0].line === 1 && s1[0].severity === "warn",
      "the stray-let leak is a file-level finding at line 1, warn severity (S1)");

    t.eq(analyze("const a = 1;\nconst b = 2;\nlet c = 3;\nlet d = 4;\nlet e = 5;\nvar legacy = 0;\n")
      .length, 0,
      "a deliberate modern file (let/const majority, one var) is not a leak");
    t.eq(analyze("const a = 1;\nlet b = 2;\nconst c = 3;\n").length, 0,
      "an all-let/const file has nothing to mix");

    var s2 = analyze("var msg = `hi ${name}`;\nvar x = \"a\" + \"b\";\n");
    t.eq(s2.length, 1, "a template line plus a concat line is exactly one finding");
    t.ok(s2[0].checkId === "S2" && s2[0].line === 1 && s2[0].severity === "info",
      "the template/concat mix is a file-level finding at line 1, info severity (S2)");
    t.ok(analyze("var msg = `hi ${name}`;\n").length === 0 &&
      analyze("var x = \"a\" + \"b\";\n").length === 0,
      "template-only and concat-only files are both clean");

    var s4 = analyze("var user_count = 1;\n");
    t.eq(s4.length, 1, "a snake_case declaration is exactly one finding");
    t.ok(s4[0].checkId === "S4" && s4[0].symbol === "user_count" && s4[0].severity === "warn",
      "the snake_case finding carries the word as symbol, warn severity (S4)");

    t.eq(analyze("obj.foo_bar = 1;\n").length, 0,
      "a snake_case property access is clean (preceded by a dot)");
    t.eq(analyze("x = { my_key: 1 };\n").length, 0,
      "a snake_case word after the = is clean (RHS guard)");
    t.eq(analyze("var msg = \"user_count inside a string is fine\";\n" +
      "// user_count in a comment is fine\n").length, 0,
      "snake_case words inside strings and comments never fire (code view)");
    t.eq(analyze("var use_strict = true;\nvar userName = 1;\n").length, 0,
      "the use_strict exception and camelCase identifiers are clean");

    t.eq(analyze("// style-ok: S4\nvar user_count = 1;\n").length, 0,
      "style-ok: S4 on the line above suppresses the finding");
    t.ok(analyze(varLeakFile(["// style-ok: S1"])).length === 0 &&
      analyze(varLeakFile(["var v100 = 0;", "// style-ok: S1"])).length === 0,
      "style-ok: S1 on line 1 or 2 suppresses the file-level S1");

    var mixed = analyze(mixedFile());
    t.ok(mixed.length === 2 && hasId(mixed, "S1") && hasId(mixed, "S4"),
      "the stray let and the snake_case name fire S1 and S4 independently in one file");

    var over = analyze(mixedFile(), { S1: "error", S2: "warn", S4: "info" });
    var s1f = over.filter(function (f) { return f.checkId === "S1"; })[0];
    var s4f = over.filter(function (f) { return f.checkId === "S4"; })[0];
    t.ok(over.length === 2 && s1f.severity === "error" && s4f.severity === "info",
      "severities are data — S2 defaults to info, S1/S4 to warn, overrides hold");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
