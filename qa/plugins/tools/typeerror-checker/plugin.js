"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/typeerror-checker/plugin.js — the TypeError-pattern gate.

   Static Acorn-AST analysis (no execution, no mocks) for the TypeError
   bug classes that only surface on specific code paths: T1 var-in-loop
   captured by an async callback (error), T4 await outside an async
   function (error), T5 unguarded dereference after optional chaining
   (warn), T6 prototype attribute reads (info). Severities are data; a
   comment carrying type-ok: <checkId> on the finding's line or the line
   above suppresses that finding.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 344).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "typeerror-checker",
  kind: "tool",
  version: "1.0.0",
  description: "TypeError patterns as a gate: var-in-loop async closures, stray await, deref after ?., prototype reads",
  requires: [],
  provides: ["typeerror-checker"],
  cli: {
    options: [
      { name: "include", type: "array", target: "include",
        description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude",
        description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function (ctx) {
    /* Loud config validation: a bad severities map fails the plugin at
       startup instead of surfacing as mysterious findings mid-scan. */
    lib.normalizeSeverities(ctx.config.severities);
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var scan = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      severities: cfg.severities
    });
    var errors = 0;
    var warns = 0;
    scan.findings.forEach(function (f) {
      if (f.severity === "error") errors++;
      else if (f.severity === "warn") warns++;
    });
    var metrics = {
      files: scan.files,
      findings: scan.findings.length,
      errors: errors,
      warns: warns
    };
    if (errors === 0) {
      return {
        status: "pass",
        summary: scan.files + " files — no TypeError patterns" +
          (warns ? " (" + warns + " warn-severity)" : ""),
        metrics: metrics,
        findings: scan.findings
      };
    }
    var byCheck = {};
    scan.findings.forEach(function (f) {
      byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1;
    });
    var parts = Object.keys(byCheck).sort().map(function (c) {
      return c + " x" + byCheck[c];
    });
    return {
      status: "fail",
      summary: errors + " error(s) in " + scan.files + " files: " + parts.join(", "),
      metrics: metrics,
      findings: scan.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
