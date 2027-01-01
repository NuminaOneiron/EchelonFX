"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/style-consistency-checker/plugin.js — the style gate.

   One project, one accent: a file that is var stays var (a stray
   let/const line in a var file is a leak, not a migration), a file picks
   template literals or + concatenation, and identifiers are camelCase.
   S1 and S2 are file-level notes; S4 is per occurrence. The mix ratio,
   the naming exceptions, and every severity are config data — the
   project's thresholds, not the tool's.

   Suppression: a comment carrying "style-ok: S1" (or S2/S4) on the
   finding's line or the line above silences that checkId; the file-level
   S1/S2 findings read the same marker window across lines 1-2.

   Retired groups (single authority): equality, debugger statements,
   console usage, and trailing whitespace are the lint gate's single
   authority, not this tool's — this gate dropped its regex versions
   of those checks once the lint pass proved strictly better, and that
   split is kept.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 346).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "style-consistency-checker",
  kind: "tool",
  version: "1.0.0",
  description: "Style drift as a gate: var/let leaks, template-vs-concat mixes, snake_case naming",
  requires: [],
  provides: ["style-consistency-checker"],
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
    /* Config values are validated loudly at the boundary — a typo must
       never silently disable a check or bend the ratio. */
    lib.validateConfig(ctx.config);
    var cfg = ctx.config;
    var scan = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      esMixRatio: cfg.esMixRatio,
      namingExceptions: cfg.namingExceptions,
      severities: cfg.severities
    });
    var errors = scan.findings.filter(function (f) { return f.severity === "error"; });
    var warns = 0;
    var infos = 0;
    scan.findings.forEach(function (f) {
      if (f.severity === "warn") warns++;
      else if (f.severity === "info") infos++;
    });
    if (errors.length === 0) {
      return {
        status: "pass",
        summary: scan.files + " files — style consistent" +
          (scan.findings.length ? " (" + warns + " warn, " + infos + " info)" : ""),
        metrics: { files: scan.files, findings: scan.findings.length, warns: warns },
        findings: scan.findings
      };
    }
    var readErrors = 0;
    var byCheck = {};
    errors.forEach(function (f) {
      byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1;
      if (f.checkId === "READ") readErrors++;
    });
    var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
    var label = readErrors === errors.length ? "unreadable file(s)" : "error-severity finding(s)";
    return {
      status: "fail",
      summary: errors.length + " " + label + " in " + scan.files + " files: " + parts.join(", "),
      metrics: { files: scan.files, findings: scan.findings.length, errors: errors.length },
      findings: scan.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
