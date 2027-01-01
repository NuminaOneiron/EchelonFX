"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/dead-code-analyzer/plugin.js — the dead-code gate.

   Defined-but-never-referenced surface: dead exports (DC1, error), orphan
   files (DC2, warn), dead local functions (DC3, info). Entry files are
   data (globs); test files count as consumers by default — a self-hosting
   harness's selftests are legitimate consumers.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 354).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "dead-code-analyzer",
  kind: "tool",
  version: "1.0.0",
  description: "Dead code: unused exports (DC1), orphan files (DC2), dead local functions (DC3)",
  requires: ["dependency-graph", "api-surface-checker"],
  provides: ["dead-code-analyzer"],
  cli: {
    options: [
      { name: "no-tests", type: "flag", target: "includeTests",
        description: "do not count test files as usage consumers (they stay checked)", value: false },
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
    var res = lib.analyze({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      entryFiles: cfg.entryFiles,
      includeTests: cfg.includeTests !== false,
      severities: cfg.severities
    });
    var errors = res.findings.filter(function (f) { return f.severity === "error"; });
    var byCheck = {};
    res.findings.forEach(function (f) { byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1; });
    if (errors.length === 0) {
      var rest = res.findings.length;
      return {
        status: "pass",
        summary: res.files + " files — no dead exports (" + res.census.exportsChecked +
          " export(s) checked, " + res.census.entries + " entr(ies) exempt)" +
          (rest ? "; " + rest + " lower-severity finding(s)" : ""),
        metrics: {
          files: res.files, exports: res.census.exportsChecked,
          functions: res.census.functionsChecked, findings: res.findings.length
        },
        findings: res.findings
      };
    }
    var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
    return {
      status: "fail",
      summary: errors.length + " dead export(s) in " + res.files + " files: " + parts.join(", "),
      metrics: { files: res.files, findings: res.findings.length, errors: errors.length },
      findings: res.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
