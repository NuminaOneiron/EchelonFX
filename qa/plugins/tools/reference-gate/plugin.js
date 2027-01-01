"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/reference-gate/plugin.js — the reference gate plugin.

   Fails on error-severity findings (R1 dangling imports, matched R3+
   families); R2 unresolvable path mentions carry warn severity — prose
   legitimately references files by basename elsewhere, so R2 reports
   rather than blocks (family severities are configurable data; R1/R2
   severities are fixed by the check definitions).

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 310).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var lib = require("./lib.js");

module.exports = {
  name: "reference-gate",
  kind: "tool",
  version: "1.0.0",
  description: "Reference integrity: dangling imports, stale path mentions, pattern families with suppression",
  requires: [],
  provides: ["reference-gate"],
  cli: {
    options: [
      { name: "include", type: "array", target: "include", description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude", description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function () {
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var res = lib.checkFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      checkRelativeImports: cfg.checkRelativeImports !== false,
      checkPathMentions: cfg.checkPathMentions !== false,
      mentionRoots: (cfg.mentionRoots || []).map(function (r) {
        return path.resolve(ctx.paths.projectRoot, r);
      }),
      families: cfg.families || []
    });
    var errors = res.findings.filter(function (f) { return f.severity === "error"; });
    var warns = res.findings.filter(function (f) { return f.severity !== "error"; });
    if (errors.length) {
      var sample = errors.slice(0, 5).map(function (f) {
        return f.file + ":" + f.line + " " + f.checkId + " " + f.evidence;
      });
      return {
        status: "fail",
        summary: errors.length + " error(s), " + warns.length + " warn(s) in " + res.files +
          " files — " + sample.join(" | ") + (errors.length > 5 ? " …" : ""),
        metrics: { files: res.files, errors: errors.length, warns: warns.length },
        findings: res.findings
      };
    }
    return {
      status: "pass",
      summary: res.files + " files; " + (warns.length ? warns.length + " warn(s)" : "no findings"),
      metrics: { files: res.files, errors: 0, warns: warns.length },
      findings: res.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
