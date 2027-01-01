"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/format-gate-selftest/plugin.js — format gate, pinned.

   Every rule fires on a violating fixture; fixContent leaves a clean tree;
   the verdict cache serves clean files without recomputation, a rule
   change resets the whole generation, and scope-cache retention evicts
   orphaned scope caches (bounded state).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fs = require("fs");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var fsx = require("../../../core/services.js");

module.exports = {
  name: "format-gate-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Format-gate invariants: rules, fix round-trip, verdict cache, generation reset, scope-cache retention",
  requires: ["format-gate", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = ctx.services["format-gate"];
    var slot = slotctx.openSlot(ctx, "format-gate-selftest");

    var bad = "var a = 1;   \n\n\n\tvar b = 2;\nvar c = 3; // no final newline";
    var v = lib.scanContent({ content: bad, rules: {} });
    var hit = {};
    v.forEach(function (x) { hit[x.rule] = true; });
    t.ok(hit.trailingWhitespace, "trailingWhitespace detected");
    t.ok(hit.doubleBlankLines, "doubleBlankLines detected");
    t.ok(hit.tabIndentation, "tabIndentation detected");
    t.ok(hit.finalNewline, "finalNewline detected");

    var long = new Array(130).join("x") + "\n";
    t.ok(lib.scanContent({ content: long, rules: {} }).some(function (x) { return x.rule === "maxLineLength"; }),
      "maxLineLength detected");

    var fix = lib.fixContent({ content: bad, rules: {} });
    t.ok(fix.fixes > 0, "fixes applied");
    t.eq(lib.scanContent({ content: fix.content, rules: {} }).length, 0, "fixed content rescans clean");

    /* Scan/fix predicate parity: a MIXED tab-then-spaces indent is not a
       tabIndentation violation (the scan requires tab run + non-whitespace),
       so the fixer must never rewrite it either — a file the scanner called
       clean can never be touched by a fix triggered for another rule. A
       genuinely tab-indented line is both flagged and fixed. */
    var mixed = "\t  var m = 1;\n";
    t.eq(lib.scanContent({ content: mixed, rules: {} }).length, 0, "mixed tab+space indent scans clean");
    var mixedFix = lib.fixContent({ content: mixed, rules: {} });
    t.eq(mixedFix.fixes, 0, "mixed tab+space indent is never rewritten by the fixer");
    t.eq(mixedFix.content, mixed, "the mixed-indent line survives fixContent byte-identical");
    var tabbed = "\tvar t = 1;\n";
    t.eq(lib.scanContent({ content: tabbed, rules: {} }).length, 1, "a tab-indented line is flagged");
    t.ok(lib.fixContent({ content: tabbed, rules: {} }).fixes > 0, "a tab-indented line is fixed");

    /* Line-ending convention preservation: --fix must re-serialize a CRLF
       file with its own convention (autocrlf=true Windows checkouts), not
       rewrite every line ending LF. Mirrors the C# DetectEol: CRLF wins iff
       any CRLF is present and CRLF count >= lone-LF count; pure LF, lone
       CR, and empty stay LF. */
    t.eq(lib.fixContent({ content: "var a = 1;  \r\nvar b = 2;\r\n", rules: {} }).content,
      "var a = 1;\r\nvar b = 2;\r\n",
      "a CRLF file is fixed and re-serialized CRLF (no whole-file line-ending churn)");
    t.eq(lib.fixContent({ content: "var a = 1;  \nvar b = 2;\n", rules: {} }).content,
      "var a = 1;\nvar b = 2;\n",
      "an LF file is fixed and re-serialized LF (pre-fix behavior, byte-identical)");
    t.eq(lib.fixContent({ content: "var a = 1;  \r\rvar b = 2;\n", rules: {} }).content,
      "var a = 1;  \r\rvar b = 2;\n",
      "lone-CR content (no CRLF) stays on the LF convention, byte-identical");
    var crlfDominant = "var a = 1;  \r\nvar b = 2;\r\nvar c = 3;\n";
    t.ok(lib.fixContent({ content: crlfDominant, rules: {} }).content.indexOf("\r\n") !== -1,
      "a CRLF-dominant mixed file fixes onto the CRLF convention");
    var lfDominant = "var a = 1;  \nvar b = 2;\nvar c = 3;\r\n";
    t.ok(lib.fixContent({ content: lfDominant, rules: {} }).content.indexOf("\r") === -1,
      "an LF-dominant mixed file fixes onto the LF convention (stray CRLF absorbed)");

    t.ok(
      lib.generationKey({ maxLineLength: 80 }) !== lib.generationKey({ maxLineLength: 120 }),
      "generation key tracks rule changes"
    );

    /* Cache behavior over a real fixture tree. */
    var proj = path.join(slot, "proj");
    fsx.ensureDir(proj);
    fsx.writeTextAtomic(path.join(proj, "good.js"), "var g = 1;\n");
    fsx.writeTextAtomic(path.join(proj, "bad.js"), "var b = 2;  \n");
    var cacheFile = path.join(slot, "cache.json");
    function scan(mode, rules, cache) {
      return lib.scanFiles({
        root: proj, include: ["**/*.js"], exclude: [],
        rules: rules || {}, cacheFile: cache === undefined ? cacheFile : cache, mode: mode
      });
    }

    var s1 = scan("check");
    t.ok(s1.violations.length === 1 && s1.computed === 2, "scan finds the violation, computes both files");
    var s2 = scan("check");
    t.ok(s2.cacheHits === 1 && s2.computed === 1, "clean file served from cache; dirty always recomputed");
    var s3 = scan("check", { maxLineLength: 60 });
    t.ok(s3.cacheHits === 0, "rule change resets the cache generation");

    var fixed = lib.fixFiles({ root: proj, include: ["**/*.js"], exclude: [], rules: {} });
    t.eq(fixed.length, 1, "fixFiles rewrites the dirty file");
    var after = scan("check", {}, null);
    t.eq(after.violations.length, 0, "tree is clean after fixFiles");

    /* Scope-cache retention: every include/exclude scope mints its own
       hash-named cache; orphaned scopes age out by modified time, the
       newest `retention` survive, and unrelated files are never touched. */
    var stateDir = path.join(slot, "state");
    fsx.ensureDir(stateDir);
    var live = path.join(stateDir, "format-cache.0123456789abcdef.json");
    fsx.writeTextAtomic(live, "{}");
    fsx.writeTextAtomic(path.join(stateDir, "format-cache.fedcba9876543210.json"), "{}");
    var oldest = path.join(stateDir, "format-cache.1111111111111111.json");
    fsx.writeTextAtomic(oldest, "{}");
    /* Backdate the oldest past any same-millisecond tie with the others. */
    var past = new Date(Date.now() - 60000);
    fs.utimesSync(oldest, past, past);
    fsx.writeTextAtomic(path.join(stateDir, "unrelated.json"), "{}");
    var swept = lib.sweepScopeCaches(live, 2);
    t.eq(swept.length, 1, "retention keeps the newest two, evicts the backdated one");
    t.eq(swept[0], "format-cache.1111111111111111.json", "the evicted name is reported");
    t.ok(fsx.isFile(live), "the live cache survives the sweep");
    t.ok(fsx.isFile(path.join(stateDir, "unrelated.json")),
      "files outside the cache family are never touched");
    t.eq(lib.sweepScopeCaches(live, 0).length, 0,
      "a non-positive retention is a no-op (validated at init)");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
