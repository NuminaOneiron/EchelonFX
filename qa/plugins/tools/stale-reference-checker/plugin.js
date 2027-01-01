"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/stale-reference-checker/plugin.js — the stale-pointer gate.

   Comments that name files which no longer exist (SR1, warn) and named
   imports the target module does not export (SR2, error). Adjacent to the
   reference gate: R1 catches dangling import PATHS, this catches dangling
   mentions and dangling NAMES. Prose, placeholders, absolute paths, and
   the harness's runtime-state vocabulary are all classified, not flagged.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 356).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "stale-reference-checker",
  kind: "tool",
  version: "1.0.0",
  description: "Stale references: comment path mentions that resolve nowhere (SR1), missing named imports (SR2)",
  requires: ["api-surface-checker"],
  provides: ["stale-reference-checker"],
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
    var generatedRoots = (cfg.generatedRoots || []).map(function (g) {
      return g.replace("$STATE", ctx.paths.locations.state)
        .replace("$LOGS", ctx.paths.locations.logs)
        .replace("$BACKUPS", ctx.paths.locations.backups);
    });
    var scan = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      mentionRoots: cfg.mentionRoots,
      runtimeStateNames: cfg.runtimeStateNames,
      generatedRoots: generatedRoots
    });
    var errors = scan.findings.filter(function (f) { return f.severity === "error"; });
    var warns = scan.findings.length - errors.length;
    if (errors.length === 0) {
      return {
        status: "pass",
        summary: scan.files + " files — " + scan.census.mentions + " path mention(s), " +
          scan.census.namedImports + " named import(s), all resolve" +
          (warns ? " (" + warns + " stale mention(s))" : ""),
        metrics: {
          files: scan.files, mentions: scan.census.mentions,
          namedImports: scan.census.namedImports, warns: warns
        },
        findings: scan.findings
      };
    }
    return {
      status: "fail",
      summary: errors.length + " missing named import(s) and " + warns +
        " stale mention(s) in " + scan.files + " files",
      metrics: { files: scan.files, findings: scan.findings.length, errors: errors.length },
      findings: scan.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
