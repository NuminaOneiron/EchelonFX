"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/benchmark-baseline/plugin.js — the benchmark gate plugin.

   Disabled by default; informational by default (failOn "never"). A
   project hardens it by committing baselines as data and
   setting failOn to "error" (regressions) — the variance-aware band
   (median + max(3xMAD, 12%)) is what keeps shared-host noise from
   masquerading as a regression.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 430).
   ───────────────────────────────────────────────────────────────────────────── */

var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "benchmark-baseline",
  kind: "tool",
  version: "1.1.0",
  description: "Wall-clock benchmark gate: median+MAD bands over committed baselines as data",
  requires: [],
  provides: ["benchmark-baseline"],
  cli: {
    options: [
      { name: "runs", type: "value", target: "runsPerBenchmark",
        description: "measurement runs per benchmark", parse: "int" },
      { name: "min-pct", type: "value", target: "minPct", description:
        "allowed deviation from baseline (percent)", parse: "number" }
    ]
  },

  init: function (ctx) {
    if (ctx.config.failOn !== undefined) {
      fsx.assertOneOf(ctx.config.failOn, ["error", "warn", "never"], "benchmark-baseline.config.failOn");
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    if (!cfg.benchmarks || !cfg.benchmarks.length) {
      return { status: "skip", summary: "no benchmarks configured", metrics: { benchmarks: 0 } };
    }
    var res = lib.scanBenchmarks({
      root: ctx.paths.projectRoot,
      benchmarks: cfg.benchmarks,
      baselines: cfg.baselines || {},
      runsPerBenchmark: cfg.runsPerBenchmark,
      madK: cfg.madK,
      minPct: cfg.minPct
    });
    var failOn = cfg.failOn || "never";
    var fatal = res.findings.filter(function (f) {
      if (failOn === "error") return f.severity === "error";
      if (failOn === "warn") return true;
      return false;
    });
    if (!res.findings.length) {
      return {
        status: "pass",
        summary: res.checks.length + " benchmark(s) inside their bands",
        metrics: { benchmarks: res.checks.length, findings: 0 }
      };
    }
    if (!fatal.length) {
      return {
        status: "pass",
        summary: res.findings.length + " finding(s) reported (failOn: " + failOn + ") — first: " +
          res.findings[0].file + " " + res.findings[0].evidence,
        metrics: { benchmarks: res.checks.length, findings: res.findings.length, fatal: 0 }
      };
    }
    var first = fatal[0];
    return {
      status: "fail",
      summary: fatal.length + " fatal benchmark finding(s) — first: " + first.file + " " + first.evidence,
      metrics: { benchmarks: res.checks.length, findings: res.findings.length, fatal: fatal.length }
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
