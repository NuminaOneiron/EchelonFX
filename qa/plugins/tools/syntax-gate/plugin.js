"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/syntax-gate/plugin.js — the syntax gate plugin.

   The cheapest foundational gate: every matched .js file must parse.
   A parse failure is an error finding (SY1), never a silent green; torn
   reads under concurrent writers are debounced (re-read once); files that
   vanish mid-scan are counted honestly, never findings; any other read
   error is an unreadable finding (SY2) — a gate can never read a missing
   file as clean.

   WHY a parse gate at all: a tree that does not parse cannot be reasoned
   about by any other gate or test — this gate runs before them so its
   findings carry the most information per millisecond spent.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 280).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "syntax-gate",
  kind: "tool",
  version: "1.0.0",
  description: "Every scanned .js file must parse (acorn, vendored); parse failures are errors, never silent",
  requires: [],
  provides: ["syntax-gate"],
  cli: {
    options: [
      { name: "include", type: "array", target: "include",
        description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude",
        description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function () {
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var scan = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude
    });
    if (scan.findings.length === 0) {
      var note = "";
      if (scan.tolerated) note = " (" + scan.tolerated + " torn-read tolerated)";
      if (scan.skipped) note += " (" + scan.skipped + " vanished, counted)";
      return {
        status: "pass",
        summary: scan.files + " files parse clean" + note,
        metrics: {
          files: scan.files,
          parsed: scan.parsed,
          tolerated: scan.tolerated,
          skipped: scan.skipped,
          unreadable: scan.unreadable
        },
        findings: scan.findings
      };
    }
    /* Every checkId class is named (SY1 and SY2): a SY2-only failure must
       never read as "N parse errors". */
    var byCheck = {};
    scan.findings.forEach(function (f) { byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1; });
    var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
    var first = scan.findings[0];
    return {
      status: "fail",
      summary: scan.findings.length + " finding(s) in " + scan.files + " files: " +
        parts.join(", ") + " — first: " + first.file + ":" + first.line + " " + first.evidence,
      metrics: {
        files: scan.files,
        parsed: scan.parsed,
        findings: scan.findings.length,
        tolerated: scan.tolerated,
        skipped: scan.skipped,
        unreadable: scan.unreadable
      },
      findings: scan.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
