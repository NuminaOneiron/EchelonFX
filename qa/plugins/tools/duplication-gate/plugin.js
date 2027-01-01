"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/duplication-gate/plugin.js — the duplication gate plugin.

   Copy-paste drift finder: exact-duplicate normalized spans across files
   (and, at an elevated threshold, repeated blocks inside one file).
   Informational by default (exit 0, findings guide consolidation) —
   that posture is kept via failOn: "never", and a project can harden
   it to "warn"/"error" as data.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 340).
   ───────────────────────────────────────────────────────────────────────────── */

var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "duplication-gate",
  kind: "tool",
  version: "1.1.0",
  description: "Structural duplication finder: normalized windows, verified hashes, subsumption, dup-ok suppression",
  requires: [],
  provides: ["duplication-gate"],
  cli: {
    options: [
      { name: "threshold", type: "value", target: "threshold",
        description: "minimum window line count to report", parse: "int" },
      { name: "include", type: "array", target: "include", description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude", description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function (ctx) {
    var cfg = ctx.config;
    /* A typo must never silently disable the gate: threshold and
       minInternal are positive integers, failOn is a known value. */
    fsx.assertPositiveInt(cfg.threshold, "duplication-gate.config.threshold");
    if (cfg.minInternal !== undefined) {
      fsx.assertPositiveInt(cfg.minInternal, "duplication-gate.config.minInternal");
    }
    if (cfg.failOn !== undefined) {
      fsx.assertOneOf(cfg.failOn, ["error", "warn", "never"], "duplication-gate.config.failOn");
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var scan = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      threshold: cfg.threshold,
      minInternal: cfg.minInternal,
      severity: cfg.severity
    });
    var failOn = cfg.failOn || "never";
    var fatal = scan.findings.filter(function (f) {
      if (failOn === "error") return f.severity === "error";
      if (failOn === "warn") return f.severity === "error" || f.severity === "warn";
      return false;
    });
    /* READ findings (unreadable files) are fatal regardless — an
       unreadable file must never read as "no duplication". */
    var readErrors = scan.findings.filter(function (f) { return f.checkId === "READ"; });
    if (readErrors.length) {
      return {
        status: "fail",
        summary: readErrors.length + " unreadable file(s) — first: " +
          readErrors[0].file + " (" + readErrors[0].evidence + ")",
        metrics: { files: scan.files, threshold: cfg.threshold, unreadable: readErrors.length },
        findings: scan.findings
      };
    }

    if (scan.findings.length === 0) {
      return {
        status: "pass",
        summary: scan.files + " files unique at threshold " + cfg.threshold,
        metrics: { files: scan.files, threshold: cfg.threshold, findings: 0 },
        findings: scan.findings
      };
    }
    var first = scan.findings[0];
    if (fatal.length === 0) {
      return {
        status: "pass",
        summary: scan.findings.length + " duplicate block(s) reported (failOn: " + failOn +
          ") — first: " + first.file + ":" + first.line,
        metrics: { files: scan.files, threshold: cfg.threshold, findings: scan.findings.length },
        findings: scan.findings
      };
    }
    return {
      status: "fail",
      summary: fatal.length + " duplication finding(s) treated as fatal — first: " +
        first.file + ":" + first.line + " " + first.symbol,
      metrics: { files: scan.files, threshold: cfg.threshold, findings: scan.findings.length, fatal: fatal.length },
      findings: scan.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
