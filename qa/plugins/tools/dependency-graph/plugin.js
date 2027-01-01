"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/dependency-graph/plugin.js — cycles and layer inversions.

   The intra-project require graph must be acyclic (a cycle is a wiring
   defect: initialization order becomes load order, which is arbitrary),
   and — when the project declares layers — dependencies may only point
   down the stack. Both are structural facts about the tree, checked with
   the shared graph belt.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 352).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "dependency-graph",
  kind: "tool",
  version: "1.0.0",
  description: "Module graph: cycles are errors (DG1), layer inversions errors (DG2); layers as data",
  requires: [],
  provides: ["dependency-graph"],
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
    var graph = lib.buildModuleGraph({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude
    });
    var findings = [];
    lib.findCycles(graph.edges).forEach(function (cycle) {
      findings.push({
        type: "dependency-graph", checkId: "DG1", severity: "error", file: cycle[0], line: 0,
        evidence: cycle.join(" -> "),
        verdict: "dependency cycle — initialization order becomes load order"
      });
    });
    if (cfg.layers && cfg.layers.length) {
      lib.findLayerViolations(graph.edges, cfg.layers).forEach(function (v) {
        findings.push({
          type: "dependency-graph", checkId: "DG2", severity: "error", file: v.from, line: 0,
          evidence: v.from + " (" + v.fromLayer + ") requires " + v.to + " (" + v.toLayer + ")",
          verdict: "layer inversion — dependencies must point down the stack"
        });
      });
    }
    var errors = findings.length;
    if (errors === 0) {
      var edgeCount = 0;
      Object.keys(graph.edges).forEach(function (f) { edgeCount += graph.edges[f].length; });
      return {
        status: "pass",
        summary: graph.files + " files, " + edgeCount + " intra-project require edge(s), " +
          "0 cycles" + (cfg.layers && cfg.layers.length ? ", 0 inversions" : ""),
        metrics: { files: graph.files, edges: edgeCount, unresolved: graph.unresolved.length },
        findings: findings
      };
    }
    var byCheck = {};
    findings.forEach(function (f) { byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1; });
    var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
    return {
      status: "fail",
      summary: errors + " graph violation(s): " + parts.join(", "),
      metrics: { files: graph.files, findings: errors, unresolved: graph.unresolved.length },
      findings: findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
