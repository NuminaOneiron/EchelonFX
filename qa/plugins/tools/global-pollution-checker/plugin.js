"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/global-pollution-checker/plugin.js — the global-pollution
   gate.

   An assignment that creates a global by accident (`foo = 1` with no
   declaration) is state that outlives the module and collides with every
   other file — the classic shared-mutable-state bug. GP1 (warn by
   default): undeclared assignment/update targets and non-allowlisted
   window/globalThis/global member writes. GP2 (info): local declarations
   shadowing well-known global API names.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 343).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "global-pollution-checker",
  kind: "tool",
  version: "1.0.0",
  description: "No unintended globals: undeclared assignments and global-member writes (scope analysis)",
  requires: [],
  provides: ["global-pollution-checker"],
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
    var globals = {};
    (cfg.globals || []).forEach(function (g) { globals[g] = true; });
    var scan = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      globals: Object.keys(globals),
      writableGlobals: cfg.writableGlobals,
      globalApis: cfg.globalApis
    });
    var errors = scan.findings.filter(function (f) { return f.severity === "error"; });
    var gp1 = scan.findings.filter(function (f) { return f.checkId === "GP1"; }).length;
    var gp2 = scan.findings.filter(function (f) { return f.checkId === "GP2"; }).length;
    if (errors.length === 0 && gp1 === 0) {
      return {
        status: "pass",
        summary: scan.files + " files — no implicit globals" +
          (gp2 ? " (" + gp2 + " shadow-info)" : ""),
        metrics: { files: scan.files, gp1: gp1, gp2: gp2 },
        findings: scan.findings
      };
    }
    /* Fail summary names every checkId class (READ included): a
       READ-only failure must never read as "0 implicit globals". */
    var counts = {};
    scan.findings.forEach(function (f) {
      counts[f.checkId] = (counts[f.checkId] || 0) + 1;
    });
    var tally = Object.keys(counts).sort().map(function (c) { return c + " x" + counts[c]; });
    return {
      status: "fail",
      summary: scan.findings.length + " finding(s) in " + scan.files + " files: " + tally.join(", "),
      metrics: { files: scan.files, gp1: gp1, gp2: gp2, findings: scan.findings.length },
      findings: scan.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
