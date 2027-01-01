"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/stale-reference-selftest/plugin.js — stale references,
   pinned.

   SR1's classification ladder (resolving mentions, prose joins, prose,
   placeholders, runtime state, suppression, the .jsonl extension) and
   SR2's named-import check (ESM and CommonJS destructuring, present and
   missing names, rename direction — the exported name, never the local
   alias — and the unparseable-target census).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var lib = require("../../tools/stale-reference-checker/lib.js");

function scan(proj, extra) {
  return lib.scanFiles(Object.assign({
    root: proj,
    include: ["**/*.js", "**/*.mjs", "**/*.ts"],
    exclude: [],
    mentionRoots: [],
    runtimeStateNames: ["harness-state.json"],
    generatedRoots: [path.join(proj, "state")]
  }, extra || {}));
}

module.exports = {
  name: "stale-reference-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Stale-reference invariants: mention classification ladder, prose joins, named-import checks",
  requires: ["stale-reference-checker", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var slot = slotctx.openSlot(ctx, "stale-reference-selftest");
    var proj = path.join(slot, "proj");

    slotctx.writeFixtures(proj, {
      "real.js": "module.exports = { present: 1 };\n",
      "notes.js": [
        "// see real.js for the implementation",
        "// gone.js was removed last week",
        "// frameworks like Node.js and Next.js handle this",
        "// copy foo.js into bar.js as a sketch",
        "// state: harness-state.json is runtime data",
        "// report run-42.json is a generated artifact",
        "// absolute /tmp/scratch.js paths are outside the tree",
        "// old.js truly does not exist — stale-ok: SR1, kept deliberately",
        "module.exports = {};"
      ].join("\n"),
      "imports.mjs": "import { present, absent } from \"./real.js\";\nvoid present; void absent;\n",
      "cjs.js": "var { present, missing } = require(\"./real.js\");\nvoid present; void missing;\n",
      "unparseable-target.ts": "export const anything: number = 1;\n",
      "from-ts.ts": "import { anything } from \"./unparseable-target.ts\";\nvoid anything;\n"
    });

    var res = scan(proj);
    var sr1 = res.findings.filter(function (f) { return f.checkId === "SR1"; });
    var sr2 = res.findings.filter(function (f) { return f.checkId === "SR2"; });

    t.eq(sr1.length, 1, "exactly one stale mention survives the classification ladder");
    t.eq(sr1[0].file, "notes.js", "the stale mention is in the commenting file");
    t.ok(sr1[0].evidence.indexOf("gone.js") !== -1, "the stale mention names the token");
    t.eq(sr1[0].severity, "warn", "the stale mention carries warn severity (SR1)");
    t.ok(res.census.skippedProse >= 1, "product prose (Node.js/Next.js) is classified, not flagged");
    t.ok(res.census.skippedPlaceholder >= 1, "placeholder stems (foo.js/bar.js) are classified");
    t.ok(res.census.skippedGenerated >= 2,
      "runtime-state names and run-N.json artifacts are classified");

    t.eq(sr2.length, 2, "the ESM and CommonJS missing names both surface");
    t.ok(sr2.every(function (f) { return f.severity === "error"; }),
      "the missing-name findings carry error severity (SR2)");
    t.ok(sr2.some(function (f) {
      return f.file === "imports.mjs" && f.evidence.indexOf("absent") !== -1;
    }), "the ESM missing name is SR2");
    t.ok(sr2.some(function (f) {
      return f.file === "cjs.js" && f.evidence.indexOf("missing") !== -1;
    }), "the CommonJS destructured missing name is SR2");
    t.ok(res.census.unparseableTargets >= 1,
      "an unparseable target (TypeScript) is an honest census skip");

    /* Mention roots: a mention resolving from a configured root is clean. */
    slotctx.writeFixtures(proj, {
      "deeper/rooted.js": "// the shared lib lives at root-lib.js\nmodule.exports = {};\n",
      "deeper/root-lib.js": "module.exports = {};\n"
    });
    var withRoots = scan(proj, { mentionRoots: ["deeper"] });
    t.eq(withRoots.findings.filter(function (f) {
      return f.checkId === "SR1" && f.evidence.indexOf("root-lib.js") !== -1;
    }).length, 0, "a mention resolving from a mention root is clean");

    /* Bare-name resolution (the basename-index rule): a bare
       filename that exists ANYWHERE in the scanned set is a reference to
       a real file — "plugin.js" style convention mentions never warn. */
    slotctx.writeFixtures(proj, {
      "narrator.js": "// wiring lives in real.js, see also plugin.js\nmodule.exports = {};\n",
      "nested/plugin.js": "module.exports = {};\n"
    });
    var withBare = scan(proj);
    t.eq(withBare.findings.filter(function (f) {
      return f.checkId === "SR1" && f.file === "narrator.js";
    }).length, 0,
      "bare names that exist in the scanned set resolve (plugin.js, real.js)");
    t.ok(withBare.census.resolvedBasename >= 1,
      "bare-name resolutions are counted in the census (plugin.js lives in nested/)");

    /* Block-comment markers: a mention deep inside a block comment
       reports its PHYSICAL line, and a ref-ok: path marker anywhere in
       the carrying comment suppresses that comment's mentions (the
       reference gate's whole-comment grammar — one marker, both gates).
       The marked and unmarked mentions live in separate comments. */
    slotctx.writeFixtures(proj, {
      "blocknote.js": [
        "/* provenance: ported from dev/tools/origin-tool.js,",
        "   ref-ok: path (resolves only in the source project) */",
        "/* roadmap: still to wire (see ghost/deep.js) */",
        "module.exports = {};"
      ].join("\n") + "\n"
    });
    var withBlock = scan(proj);
    var blockFindings = withBlock.findings.filter(function (f) {
      return f.checkId === "SR1" && f.file === "blocknote.js";
    });
    t.eq(blockFindings.length, 1, "the unmarked deep mention is found, the marked one suppressed");
    t.eq(blockFindings[0].line, 3, "the finding carries the mention's physical line");
    t.ok(blockFindings[0].evidence.indexOf("ghost/deep.js") !== -1,
      "the surviving finding names the unmarked mention");

    /* Generated roots: mentions under a generated dir skip. */
    slotctx.writeFixtures(proj, {
      "gen-note.js": "// output lands in state/out.json\nmodule.exports = {};\n"
    });
    var withGen = scan(proj);
    t.eq(withGen.findings.filter(function (f) {
      return f.checkId === "SR1" && f.evidence.indexOf("state/out.json") !== -1;
    }).length, 0, "a mention under a generated root skips");

    /* The suppression marker on the import line. */
    slotctx.writeFixtures(proj, {
      "suppressed.js": "var { nope } = require(\"./real.js\"); // stale-ok: SR2\nvoid nope;\n"
    });
    var withSup = scan(proj);
    t.eq(withSup.findings.filter(function (f) {
      return f.checkId === "SR2" && f.file === "suppressed.js";
    }).length, 0, "stale-ok: SR2 on the import line suppresses");

    /* SR2 rename direction: "a as b" imports the target's export "a" —
       the name BEFORE as is validated, never the local alias. The same
       import text is clean against a target exporting the real name and
       fires against a target exporting only the alias. */
    slotctx.writeFixtures(proj, {
      "exports-real.js": "module.exports = { realName: 1 };\n",
      "exports-alias.js": "module.exports = { alias: 1 };\n",
      "rename-clean.mjs": "import { realName as alias } from \"./exports-real.js\";\nvoid alias;\n",
      "rename-bad.mjs": "import { realName as alias } from \"./exports-alias.js\";\nvoid alias;\n"
    });
    var withRename = scan(proj);
    var renameFindings = withRename.findings.filter(function (f) {
      return f.file === "rename-clean.mjs" || f.file === "rename-bad.mjs";
    });
    t.eq(renameFindings.length, 1,
      "a rename importing a real export is clean; the same rename against an alias-only target fires SR2");
    t.ok(renameFindings[0].file === "rename-bad.mjs" &&
      renameFindings[0].checkId === "SR2" &&
      renameFindings[0].evidence.indexOf("realName") !== -1,
      "the rename check validates the exported name before as, never the local alias (SR2)");

    /* The .jsonl extension is on the candidate ladder: a mention of a
       nonexistent .jsonl file is a stale mention (the old alternation
       matched the shorter .json tail first, and the leftover letter then
       dropped the mention as a mid-identifier artifact). */
    slotctx.writeFixtures(proj, {
      "jsonl-note.js": "// replay the stream from data.jsonl\nmodule.exports = {};\n"
    });
    var withJsonl = scan(proj);
    t.ok(withJsonl.findings.some(function (f) {
      return f.checkId === "SR1" && f.file === "jsonl-note.js" &&
        f.evidence.indexOf("data.jsonl") !== -1;
    }), "a .jsonl mention that resolves nowhere fires SR1 (the extension is checked)");

    /* Prose joins split on EVERY ladder extension: "a.jsonl/b.js" with
       both files present stays clean (the join splitter once listed only
       the short extensions, so a .jsonl join fused into one unresolvable
       token and fired a false SR1). Both names are illustrative —
       ref-ok: path, stale-ok: SR1. */
    slotctx.writeFixtures(proj, {
      "a.jsonl": "1\n",
      "b.js": "module.exports = {};\n",
      "join-note.js": "// see a.jsonl/b.js for the pair\nmodule.exports = {};\n"
    });
    var withJoin = scan(proj);
    t.eq(withJoin.findings.filter(function (f) {
      return f.file === "join-note.js";
    }).length, 0, "a .jsonl prose join with both files present is split and stays clean");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
