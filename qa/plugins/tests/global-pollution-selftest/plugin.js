"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/global-pollution-selftest/plugin.js — global pollution,
   pinned.

   The scope-analysis route: bare undeclared assignments (plain, compound,
   update), declared targets staying clean, global-member writes against
   the writable list, the shadow-info class, and the global-ok
   suppression window (the line above and the finding's own line — the
   harness-wide grammar).
   ───────────────────────────────────────────────────────────────────────────── */

var tassert = require("../_helpers/tassert.js");
var lib = require("../../tools/global-pollution-checker/lib.js");

var OPTS = {
  globals: ["require", "module", "exports", "process", "console", "window", "document"],
  writableGlobals: ["allowedGlobal"],
  globalApis: ["fetch", "Event", "console"]
};

function analyze(content) {
  return lib.analyzeContent({ file: "fixture.js", content: content, globals: OPTS.globals,
    writableGlobals: OPTS.writableGlobals, globalApis: OPTS.globalApis });
}

module.exports = {
  name: "global-pollution-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Global-pollution invariants: undeclared writes, member writes, shadow-info, suppression",
  requires: ["global-pollution-checker"],
  provides: [],

  init: function () { return {}; },

  run: function () {
    var t = tassert.start();

    var bare = analyze("function f() { leak = 1; }\n");
    t.eq(bare.length, 1, "a bare assignment to an undeclared name is GP1");
    t.eq(bare[0].checkId, "GP1", "undeclared assignment classifies as GP1");
    t.eq(bare[0].severity, "warn", "the bare-assignment finding is warn severity by default (GP1)");

    var compound = analyze("function f() { counter += 1; }\n");
    t.eq(compound.length, 1, "a compound assignment (+=) to an undeclared name is GP1");

    var update = analyze("function f() { tries++; }\n");
    t.eq(update.length, 1, "an update expression (++) to an undeclared name is GP1");

    t.eq(analyze("var total = 0;\nfunction f() { total = 1; }\n").length, 0,
      "assignment to a declared module-level var is clean");
    t.eq(analyze("function f(p) { p = p || 1; return p; }\n").length, 0,
      "assignment to a parameter is clean");
    t.eq(analyze("for (var i = 0; i < 3; i++) { x(i); }\n").length, 0,
      "assignment/update to a loop declaration is clean");
    t.eq(analyze("let a = 1; const b = 2; a = b;\n").length, 0,
      "let/const declarations satisfy the scope chain");
    t.eq(analyze("function f() { var local = 1; local = 2; return local; }\n").length, 0,
      "a function-local declaration satisfies a same-function write (scopeFor route)");

    var member = analyze("window.injected = 1;\n");
    t.eq(member.length, 1, "window.X = ... outside the writable list is GP1");
    t.eq(analyze("globalThis.allowedGlobal = 1;\n").length, 0,
      "a writable-listed global-member write is clean");
    t.eq(analyze("var obj = {}; obj.window = 1;\n").length, 0,
      "a member write on a non-global object is not a global write");

    var allowed = analyze("module.exports = { a: 1 };\n");
    t.eq(allowed.length, 0, "the ambient allowlist (module.exports) is clean");

    var shadow = analyze("var Event = function () {};\n");
    t.eq(shadow.length, 1, "declaring a local named like a global API is GP2");
    t.eq(shadow[0].checkId, "GP2", "shadowing classifies as GP2");
    t.eq(shadow[0].severity, "info", "the shadow finding is info severity (GP2)");

    t.eq(analyze("var shadowLocal = window;\n").length, 0,
      "reading (not writing) window is clean");

    var supp = analyze("function f() {\n  leak = 1; // global-ok: GP1\n}\n");
    t.eq(supp.length, 0, "global-ok: GP1 on the finding line suppresses");

    /* The window is [line above, finding line] — the harness-wide
       grammar. A marker BELOW the assignment sits outside it. */
    var suppAbove = analyze("function f() {\n  // global-ok: GP1\n  leak = 1;\n}\n");
    t.eq(suppAbove.length, 0, "global-ok: GP1 on the line ABOVE the assignment suppresses too");
    var suppBelow = analyze("function f() {\n  leak = 1;\n  // global-ok: GP1\n}\n");
    t.eq(suppBelow.length, 1, "the marker on the line BELOW the assignment does not suppress");

    var nested = analyze("function outer() {\n  var ok = 1;\n  function inner() { leak2 = ok; }\n  inner();\n}\n");
    t.eq(nested.length, 1, "an undeclared write deep in nested scopes still resolves to GP1");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
