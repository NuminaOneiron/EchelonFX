"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/silent-catch-selftest/plugin.js — silent-catch, pinned.

   Every check class fires on its fixture and every clean shape stays
   clean: the AST route (both catch forms, promise .catch() excluded,
   string-literal "catch" words ignored), the handling pattern families,
   the no-silent-catch documented-swallow convention, severities as data
   (shipped defaults, per-check overrides, loud validation), and the
   catch-ok line suppression.
   ───────────────────────────────────────────────────────────────────────────── */

var tassert = require("../_helpers/tassert.js");
var lib = require("../../tools/silent-catch-checker/lib.js");

var LOG = lib.normalizePatterns([
  "\\bthrow\\b", "\\breject\\(", "process\\.stderr\\.write",
  "console\\.(warn|error|log|info|debug)", "\\blog\\.", "\\blogger\\."
], "logPatterns");
var SWALLOW = lib.normalizePatterns([
  "\\breturn\\s+null\\b", "\\breturn\\s+false\\b", "\\breturn\\s+;",
  "\\w+\\s*=\\s*null\\s*;", "\\bresolve\\("
], "swallowPatterns");

function analyze(content) {
  return lib.analyzeContent({
    file: "fixture.js", content: content,
    logPatterns: LOG, swallowPatterns: SWALLOW
  });
}

/* The severity-data variant: same belt, explicit severities table. */
function analyze2(content, severities) {
  return lib.analyzeContent({
    file: "fixture.js", content: content,
    logPatterns: LOG, swallowPatterns: SWALLOW, severities: severities
  });
}

module.exports = {
  name: "silent-catch-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Silent-catch invariants: SC1/SC2 classes, AST route, pattern families, severities as data, suppression",
  requires: ["silent-catch-checker"],
  provides: [],

  init: function () { return {}; },

  run: function () {
    var t = tassert.start();

    var sc1 = analyze("try { x(); } catch (e) {}\n");
    t.eq(sc1.length, 1, "an empty catch is exactly one finding");
    t.eq(sc1[0].checkId, "SC1", "empty catch is SC1");
    t.eq(sc1[0].severity, "error", "the empty-catch finding is error severity (SC1)");

    var commentOnly = analyze("try { x(); } catch (e) {\n  /* nothing to do */\n}\n");
    t.eq(commentOnly.length, 1, "a comment-only catch is SC1 (comment is not handling)");
    t.eq(commentOnly[0].checkId, "SC1", "comment-only body classifies as SC1");

    var bindingless = analyze("try { x(); } catch {}\n");
    t.eq(bindingless.length, 1, "the ES2019 bindingless catch {} is SC1 too");
    t.eq(bindingless[0].checkId, "SC1", "bindingless catch classifies as SC1");

    var sc2 = analyze("try { x(); } catch (e) { count += 1; total = count; }\n");
    t.eq(sc2.length, 1, "statements without handling is exactly one finding");
    t.eq(sc2[0].checkId, "SC2", "unlogged statements classify as SC2");
    t.eq(sc2[0].severity, "warn", "the unlogged-statements finding is warn severity (SC2)");

    t.eq(analyze("try { x(); } catch (e) { throw e; }\n").length, 0,
      "rethrow is handling");
    t.eq(analyze("try { x(); } catch (e) { process.stderr.write(e.message); }\n").length, 0,
      "stderr write is handling");
    t.eq(analyze("try { x(); } catch (e) { logger.warn(\"failed\", e); }\n").length, 0,
      "logger call is handling");
    t.eq(analyze("try { x(); } catch (e) { return null; }\n").length, 0,
      "return null is an acceptable swallow");
    t.eq(analyze("try { x(); } catch (e) { cache = null; }\n").length, 0,
      "variable reset is an acceptable swallow");

    var marker = analyze("try { x(); } catch (e) {\n  /* no-silent-catch: raced release */\n}\n");
    t.eq(marker.length, 0, "the documented no-silent-catch convention is honored");

    var suppressed = analyze("try { x(); } catch (e) {} // catch-ok: SC1\n");
    t.eq(suppressed.length, 0, "catch-ok: SC1 on the catch line suppresses");

    var promise = analyze("p.catch(function (e) { /* promise land */ });\n");
    t.eq(promise.length, 0, "promise .catch() callbacks are not try-catch blocks");

    var strWord = analyze([
      "var msg = \"setAttribute in catch failed:\";",
      "try { x(); } catch (e) { logger.warn(msg); }"
    ].join("\n") + "\n");
    t.eq(strWord.length, 0,
      "the word catch inside a string literal never fabricates a block");

    var nested = analyze("try { x(); } catch (e) { var o = { a: 1 }; total = o.a; }\n");
    t.eq(nested.length, 1, "a body with nested braces is still found");
    t.ok(nested[0].evidence.indexOf("{ a: 1 }") !== -1,
      "evidence carries the whole body (not truncated at the inner brace)");

    var multi = analyze("try { a(); } catch (e1) {}\ntry { b(); } catch (e2) { z(); y(); }\n");
    t.eq(multi.length, 2, "both catches in a file are found independently");
    t.ok(multi[0].checkId === "SC1" && multi[1].checkId === "SC2",
      "mixed classes in one file classify independently");

    /* Severities are data (the header-lint/encoding-gate precedent). The
       shipped config table carries the defaults; a partial map
       downgrades per checkId; bad tables refuse loudly at the plugin's
       run-top boundary — the entry that validates them. */
    var shipped = require("../../tools/silent-catch-checker/config.json").config.severities;
    t.eq(shipped, { SC1: "error", SC2: "warn" },
      "the shipped config severities table is the default (SC1 error, SC2 warn)");
    var withShipped = analyze2("try { x(); } catch (e) { z(); }\n", shipped);
    t.eq(withShipped[0].severity, "warn",
      "the shipped table drives the finding severity (SC2 warn — same as the built-in default)");
    var downgraded = analyze2("try { x(); } catch (e) {}\n", { SC1: "warn" });
    t.eq(downgraded[0].severity, "warn",
      "an overridden severity downgrades the finding (SC1 -> warn)");
    var scPlugin = require("../../tools/silent-catch-checker/plugin.js");
    t.throws(function () {
      scPlugin.run({ config: { severities: { SC9: "error" } }, paths: { projectRoot: "nowhere" } });
    }, "an unknown severities checkId key refuses loudly at the run-top boundary");
    t.throws(function () {
      scPlugin.run({ config: { severities: { SC1: "off" } }, paths: { projectRoot: "nowhere" } });
    }, "an off-vocabulary severity value refuses loudly at the run-top boundary");
    var refusalMsg = "";
    try {
      scPlugin.run({ config: { severities: { SC1: "off" } }, paths: { projectRoot: "nowhere" } });
    } catch (e) {
      refusalMsg = String(e.message);
    }
    t.ok(refusalMsg.indexOf("severities") !== -1,
      "the refusal message names the severities config key");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
