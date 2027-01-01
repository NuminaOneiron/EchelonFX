"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/silent-catch-checker/plugin.js — the silent-catch gate.

   A catch that swallows an error without logging, rethrowing, or an
   explicit documented fallback is a defect factory: the failure disappears
   and the system keeps running on stale assumptions. SC1 (empty or
   comment-only catch) is an error by default; SC2 (statements but no
   handling) is a warn. The pattern families deciding what counts as
   "handled", and each check's severity, are config data — the project's
   vocabulary, not the tool's.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 342).
   ───────────────────────────────────────────────────────────────────────────── */

var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

var SC_CHECKS = ["SC1", "SC2"];
var SC_SEVERITY_WORDS = ["error", "warn", "info"];

/* Severities as data (the header-lint/encoding-gate precedent): every key
   must name a real check and every value a severity word — a typo throws
   at the boundary instead of silently disarming a check. */
function scSeverities(raw) {
  var table = { SC1: "error", SC2: "warn" };
  var given = raw || {};
  Object.keys(given).forEach(function (id) {
    if (SC_CHECKS.indexOf(id) === -1) {
      throw new Error("silent-catch-checker: severities key " + JSON.stringify(id) +
        " is not one of " + SC_CHECKS.join(", "));
    }
    table[id] = fsx.assertOneOf(given[id], SC_SEVERITY_WORDS,
      "silent-catch-checker.config.severities." + id);
  });
  return table;
}

module.exports = {
  name: "silent-catch-checker",
  kind: "tool",
  version: "1.0.0",
  description: "No silent catches: empty catches are errors, unlogged ones warns; patterns as data",
  requires: [],
  provides: ["silent-catch-checker"],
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
    /* Run-top validation (the tool's existing boundary: the pattern
       families compile in the scan, the severity table is resolved here —
       a bad key or value refuses loudly before any file is read). */
    var scan = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      logPatterns: cfg.logPatterns,
      swallowPatterns: cfg.swallowPatterns,
      severities: scSeverities(cfg.severities)
    });
    var errors = scan.findings.filter(function (f) { return f.severity === "error"; });
    if (errors.length === 0) {
      var warns = scan.findings.length;
      return {
        status: "pass",
        summary: scan.files + " files — no silent catches" +
          (warns ? " (" + warns + " warn-severity, strict: off)" : ""),
        metrics: { files: scan.files, warns: warns },
        findings: scan.findings
      };
    }
    var byCheck = {};
    scan.findings.forEach(function (f) { byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1; });
    var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
    return {
      status: "fail",
      summary: errors.length + " empty catch(es) in " + scan.files + " files: " + parts.join(", "),
      metrics: { files: scan.files, findings: scan.findings.length, errors: errors.length },
      findings: scan.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
