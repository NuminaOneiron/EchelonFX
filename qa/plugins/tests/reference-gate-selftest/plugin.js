"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/reference-gate-selftest/plugin.js — reference gate, pinned.

   Comment extraction never misreads strings; dangling relative imports are
   flagged on the right file at the KEYWORD's line (even when the prefix
   spans a line break); mid-identifier call shapes (prequire, obj.from)
   are never imports; only UNRESOLVABLE path mentions warn; custom
   pattern families fire; the family suppression marker on the same
   comment silences the finding.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var fsx = require("../../../core/services.js");

module.exports = {
  name: "reference-gate-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Reference-gate invariants: extraction, dangling imports, anchoring, mentions, families",
  requires: ["reference-gate", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = ctx.services["reference-gate"];
    var slot = slotctx.openSlot(ctx, "reference-gate-selftest");

    /* ── Comment extraction ── */
    var src = "// line one\n/* block\n spanning */\n" +
      "var s = \"// not a comment\";\nvar u = '/* also not */';\n// real two";
    var comments = lib.extractJsComments(src);
    t.eq(comments.length, 3, "line/block comments extracted");
    t.eq(comments[0].text, " line one", "line comment text captured");
    t.ok(comments[1].text.indexOf("spanning") !== -1, "block comment spans lines");
    t.eq(comments[2].line, 6, "comment line numbers are exact");

    /* ── Dangling imports ── */
    var proj = path.join(slot, "proj");
    fsx.ensureDir(proj);
    fsx.writeTextAtomic(path.join(proj, "good.js"), "module.exports = 1;\n");
    fsx.writeTextAtomic(path.join(proj, "uses.js"), "var g = require(\"./good.js\");\n");
    fsx.writeTextAtomic(path.join(proj, "main.js"), "var lib = require(\"./missing.js\");\n");
    fsx.writeTextAtomic(path.join(proj, "idx.js"), "var i = require(\"./sub\");\n");
    fsx.ensureDir(path.join(proj, "sub"));
    fsx.writeTextAtomic(path.join(proj, "sub", "index.js"), "module.exports = 2;\n");

    var res = lib.checkFiles({
      root: proj, include: ["**/*.js"], exclude: [],
      checkRelativeImports: true, checkPathMentions: false, mentionRoots: [], families: []
    });
    var r1 = res.findings.filter(function (f) { return f.checkId === "R1"; });
    t.eq(r1.length, 1, "exactly the dangling import flagged (index.js resolution works)");
    t.eq(r1[0].file, "main.js", "flag lands on the right file");

    /* ── Path mentions ── */
    fsx.writeTextAtomic(path.join(proj, "mention.js"),
      "// see qa/core/contract.js and ghost/none.js for details\nmodule.exports = 3;\n");
    var res2 = lib.checkFiles({
      root: proj, include: ["mention.js"], exclude: [],
      checkRelativeImports: false, checkPathMentions: true,
      mentionRoots: [ctx.paths.projectRoot], families: []
    });
    var r2 = res2.findings.filter(function (f) { return f.checkId === "R2"; });
    t.eq(r2.length, 1, "only the unresolvable mention is flagged");
    t.ok(r2[0].evidence.indexOf("ghost/none.js") !== -1, "evidence names the stale path");
    t.eq(r2[0].line, 1, "a mention in a single-line comment reports its exact line");

    /* A mention deep inside a BLOCK comment reports the PHYSICAL line it
       sits on (not the comment's first line) — findings point at the
       token, and marker windows line up with where a human writes. */
    fsx.writeTextAtomic(path.join(proj, "block-mention.js"),
      "/* header\n   prose\n   see ghost/deep.js for details\n*/\nmodule.exports = 5;\n");
    var res2b = lib.checkFiles({
      root: proj, include: ["block-mention.js"], exclude: [],
      checkRelativeImports: false, checkPathMentions: true,
      mentionRoots: [], families: []
    });
    var r2b = res2b.findings.filter(function (f) { return f.checkId === "R2"; });
    t.eq(r2b.length, 1, "a block-comment mention is found");
    t.eq(r2b[0].line, 3, "the finding lands on the mention's physical line");

    /* ── Families + suppression ── */
    fsx.writeTextAtomic(path.join(proj, "family.js"),
      "// fixed in R42 /* ref-ok: round-id */\n// see also R43\nmodule.exports = 4;\n");
    var fam = { name: "round-id", pattern: "\\bR\\d{1,4}\\b", message: "round ID residue" };
    var res3 = lib.checkFiles({
      root: proj, include: ["family.js"], exclude: [],
      checkRelativeImports: false, checkPathMentions: false, mentionRoots: [],
      families: [fam]
    });
    var r3 = res3.findings.filter(function (f) { return f.checkId === "R3"; });
    t.eq(r3.length, 1, "family matches once; ref-ok suppressed the annotated comment");
    t.eq(r3[0].line, 2, "family finding lands on the unsuppressed line");

    /* ── Quoted fixture code never imports (two-view R1) ── */
    /* The string below quotes a dangling require exactly the way selftest
       fixtures stage them — the call prefix is inside a STRING literal, so
       the code view never sees it and R1 must not fire (the ref-ok: import
       marker is available for genuinely in-code deliberate danglers, not
       needed for quoted data). */
    fsx.writeTextAtomic(path.join(proj, "quoted.js"),
      "var fixture = 'var q = require(\"./quoted-ghost.js\");';\nmodule.exports = fixture;\n");
    var res4 = lib.checkFiles({
      root: proj, include: ["quoted.js"], exclude: [],
      checkRelativeImports: true, checkPathMentions: false,
      mentionRoots: [], families: []
    });
    t.eq(res4.findings.filter(function (f) { return f.checkId === "R1"; }).length, 0,
      "a require quoted inside a string literal is fixture data, never an R1 finding");

    /* The ref-ok: import marker grammar, pinned in the sandbox: a real
       in-code dangling require is suppressed when its line (or the line
       above) carries the marker — the unmarked fixture above pins the
       firing case (R1 fires). */
    fsx.writeTextAtomic(path.join(proj, "marked.js"),
      "var m = require(\"./marker-ghost.js\"); // ref-ok: import\nmodule.exports = m;\n");
    var res5 = lib.checkFiles({
      root: proj, include: ["marked.js"], exclude: [],
      checkRelativeImports: true, checkPathMentions: false,
      mentionRoots: [], families: []
    });
    t.eq(res5.findings.filter(function (f) { return f.checkId === "R1"; }).length, 0,
      "ref-ok: import on the require's line suppresses a real dangling import");

    /* ── Mid-identifier call shapes never import ── */
    /* A word character before "require" (prequire) or a member dot before
       "from" (obj.from) disqualifies the call site — helper names must
       never feed R1; the genuine unresolved require on its own line still
       does. */
    fsx.writeTextAtomic(path.join(proj, "mid-ident.js"),
      "var a = prequire(\"./nope.js\");\n" +
      "var b = obj.from(\"./nope.js\");\n" +
      "var c = require(\"./nope.js\");\n" +
      "module.exports = [a, b, c];\n");
    var res6 = lib.checkFiles({
      root: proj, include: ["mid-ident.js"], exclude: [],
      checkRelativeImports: true, checkPathMentions: false,
      mentionRoots: [], families: []
    });
    var r6 = res6.findings.filter(function (f) { return f.checkId === "R1"; });
    t.eq(r6.length, 1,
      "prequire(\"./x\") and obj.from(\"./x\") are not imports — mid-identifier matches never fire R1");
    t.eq(r6[0].line, 3, "the one R1 lands on the genuine require's line");

    /* ── Line attribution across a multi-line prefix ── */
    /* The finding anchors the KEYWORD's line, never the specifier's: a
       prefix whose whitespace spans a line break (the import keyword on
       one line, the specifier on the next) reports where the import
       STARTS — and the suppression window lines up with the keyword, so
       the marker belongs on the same line a human reads the import on. */
    fsx.writeTextAtomic(path.join(proj, "multiline.js"),
      "import\n\"./multiline-ghost.js\";\nmodule.exports = 1;\n");
    var res7 = lib.checkFiles({
      root: proj, include: ["multiline.js"], exclude: [],
      checkRelativeImports: true, checkPathMentions: false,
      mentionRoots: [], families: []
    });
    var r7 = res7.findings.filter(function (f) { return f.checkId === "R1"; });
    t.eq(r7.length, 1, "a side-effect import split across lines is still found");
    t.eq(r7[0].line, 1, "the finding anchors the keyword's line, not the specifier's");
    fsx.writeTextAtomic(path.join(proj, "multiline-marked.js"),
      "import // ref-ok: import\n\"./multiline-ghost.js\";\nmodule.exports = 2;\n");
    var res8 = lib.checkFiles({
      root: proj, include: ["multiline-marked.js"], exclude: [],
      checkRelativeImports: true, checkPathMentions: false,
      mentionRoots: [], families: []
    });
    t.eq(res8.findings.filter(function (f) { return f.checkId === "R1"; }).length, 0,
      "ref-ok: import on the KEYWORD's line suppresses a multi-line import");

    /* ── URL hosts are never path mentions ── */
    /* A scheme-qualified URL in a comment used to make the path-token
       regex see a host-qualified token that could never resolve as a
       relative project path — a guaranteed R2 false positive. A token
       directly preceded by "://" is part of a URL and is skipped; a
       genuine relative-path mention on the SAME comment still fires. */
    fsx.writeTextAtomic(path.join(proj, "url.js"),
      "// docs at https://example.com/docs/x.js and ghost/url-none.js\nmodule.exports = 6;\n");
    var res9 = lib.checkFiles({
      root: proj, include: ["url.js"], exclude: [],
      checkRelativeImports: false, checkPathMentions: true,
      mentionRoots: [], families: []
    });
    var r9 = res9.findings.filter(function (f) { return f.checkId === "R2"; });
    t.eq(r9.length, 1, "a URL host is never an R2 mention; a same-line real path still is");
    t.ok(r9[0].evidence.indexOf("ghost/url-none.js") !== -1, "the flagged evidence is the real path");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
