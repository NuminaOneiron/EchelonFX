"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/platform-portability-checker/plugin.js — the portability
   gate.

   The harness's own cross-platform doctrine (identical behavior on Linux
   and Windows) enforced against the scanned JS surface: hardcoded /tmp
   literals, unguarded shell:true, POSIX-only platform branches, and
   POSIX-only child_process commands. Every finding is error severity by
   default — a portability defect is a defect, not a style note. The
   allowlist is config data; every entry carries its reason.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 341).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "platform-portability-checker",
  kind: "tool",
  version: "1.0.0",
  description: "Cross-platform contract as a gate: /tmp literals, shell:true, POSIX-only branches and commands",
  requires: [],
  provides: ["platform-portability-checker"],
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
      exclude: cfg.exclude,
      allowlist: cfg.allowlist,
      severities: cfg.severities
    });
    var errors = scan.findings.filter(function (f) { return f.severity === "error"; });
    if (errors.length === 0) {
      return {
        status: "pass",
        summary: scan.files + " files — no unix-only assumptions (" +
          (cfg.allowlist || []).length + " documented exceptions)",
        metrics: { files: scan.files, allowlisted: (cfg.allowlist || []).length }
      };
    }
    var byCheck = {};
    errors.forEach(function (f) { byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1; });
    var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
    return {
      status: "fail",
      summary: errors.length + " portability finding(s) in " + scan.files + " files: " +
        parts.join(", "),
      metrics: { files: scan.files, findings: scan.findings.length, errors: errors.length }
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
