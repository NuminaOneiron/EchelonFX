"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/flake-detector/plugin.js — the flake detector plugin.

   Disabled by default: a campaign re-runs the project's suites N times —
   expensive by design (full campaigns are nightly scale).
   No suites configured is a reported skip. Variance across identical
   reruns is a flake finding; failing-every-run is a separate, louder
   class (deterministically failing, never flaky).

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 410).
   ───────────────────────────────────────────────────────────────────────────── */

var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "flake-detector",
  kind: "tool",
  version: "1.1.0",
  description: "Rerun-matrix flake detection: stable vs flaky (minority-fraction rate) vs deterministically failing",
  requires: ["test-runner"],
  provides: ["flake-detector"],
  cli: {
    options: [
      { name: "runs", type: "value", target: "runs", description: "rerun count per suite", parse: "int" }
    ]
  },

  init: function (ctx) {
    if (ctx.config.runs !== undefined) {
      fsx.assertPositiveInt(ctx.config.runs, "flake-detector.config.runs");
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    if (!cfg.suites || !cfg.suites.length) {
      return { status: "skip", summary: "no suites configured — nothing to rerun", metrics: { suites: 0 } };
    }
    var runs = cfg.runs || 5; /* one normalization: summary, metrics, and campaign agree */
    var campaign = lib.runCampaign({
      runs: runs,
      suites: cfg.suites,
      projectRoot: ctx.paths.projectRoot,
      engine: cfg.engine,
      runnerLib: ctx.services["test-runner"]
    });
    var classified = lib.classifyCampaign(campaign);
    var findings = lib.findingsFor(classified, cfg.severity || "error");
    if (!findings.length) {
      return {
        status: "pass",
        summary: runs + " rerun(s): all " + Object.keys(classified.bySuite).length +
          " suite(s) stable",
        metrics: { runs: runs, suites: Object.keys(classified.bySuite).length, flaky: 0, failing: 0 }
      };
    }
    var flaky = findings.filter(function (f) { return f.checkId === "FL1"; }).length;
    var failing = findings.filter(function (f) { return f.checkId === "FL2"; }).length;
    var first = findings[0];
    return {
      status: "fail",
      summary: findings.length + " flake finding(s): " + flaky + " flaky, " + failing +
        " deterministically failing — first: " + first.file + " " + first.evidence,
      metrics: { runs: runs, suites: Object.keys(classified.bySuite).length, flaky: flaky, failing: failing }
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
