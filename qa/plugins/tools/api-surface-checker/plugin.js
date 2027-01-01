"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/api-surface-checker/plugin.js — the API surface gate.

   The public export surface of every scanned file, compared against a
   stored baseline (snapshot-manifest discipline: deterministic, sorted,
   content-addressed — never a timestamp). Removed surface is a breaking
   change (AS1, error); added surface is growth to review (AS2, warn).
   The baseline is seeded on first run and rewritten only in update mode
   (the CLI flag --update-baseline; a plain standalone invocation against
   an existing baseline compares — it does not re-baseline).

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 358).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "api-surface-checker",
  kind: "tool",
  version: "1.0.0",
  description: "Export surface vs. baseline: removals break (AS1), additions need re-baselining (AS2)",
  requires: [],
  provides: ["api-surface-checker"],
  cli: {
    options: [
      { name: "update-baseline", type: "flag", target: "updateBaseline",
        description: "rewrite the baseline from the current surface (accept additions)" },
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
    var baselineFile = path.join(ctx.paths.locations.state, "api-surface-baseline.json");
    var built = lib.buildSurface(ctx.paths.projectRoot, {
      include: cfg.include, exclude: cfg.exclude
    });
    var loaded = fsx.readJsonTolerant(baselineFile);
    var baseline = loaded.ok && loaded.value ? loaded.value : null;

    if (cfg.updateBaseline || !baseline) {
      fsx.writeJsonAtomic(baselineFile, built.surface);
      return {
        status: "pass",
        summary: (cfg.updateBaseline ? "baseline updated" : "baseline seeded") + ": " +
          Object.keys(built.surface).length + " file(s) on the surface, " +
          built.unparseable.length + " unparseable skipped",
        metrics: {
          files: built.files, surfaceFiles: Object.keys(built.surface).length,
          unparseable: built.unparseable.length, seeded: baseline ? 0 : 1
        },
        findings: []
      };
    }

    var findings = lib.diffSurface(built.surface, baseline);
    var errors = findings.filter(function (f) { return f.severity === "error"; });
    var warns = findings.length - errors.length;
    if (errors.length === 0) {
      return {
        status: "pass",
        summary: Object.keys(built.surface).length + " file(s) on the surface, baseline holds" +
          (warns ? " (" + warns + " addition(s) to re-baseline)" : ""),
        metrics: { files: built.files, added: warns, unparseable: built.unparseable.length },
        findings: findings
      };
    }
    return {
      status: "fail",
      summary: errors.length + " surface removal(s) vs. baseline (" + warns + " addition(s))",
      metrics: { files: built.files, removed: errors.length, added: warns },
      findings: findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
