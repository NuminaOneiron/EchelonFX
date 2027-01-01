"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/suite-timing/plugin.js — per-plugin duration budgets.

   A read model over the harness's own persisted run reports (default: the
   newest one), never a live measurement — a timing verdict reproduces
   from the report it read. Over-budget plugins surface as ST1 findings at
   the configured severity (warn by default: durations vary by host, load,
   and cache warmth — a deliberate not-a-standing-gate posture, expressed
   as data).

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 470).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "suite-timing",
  kind: "tool",
  version: "1.0.0",
  description: "Per-plugin duration budgets over run reports: median/p90/p95 + slow tail (ST1)",
  requires: [],
  provides: ["suite-timing"],
  cli: {
    options: [
      { name: "budget", type: "value", target: "defaultBudgetMs",
        description: "default per-plugin budget in milliseconds", parse: "int" },
      { name: "lookback", type: "value", target: "lookback",
        description: "how many recent run reports to read", parse: "int" }
    ]
  },

  init: function (ctx) {
    fsx.assertPositiveInt(ctx.config.defaultBudgetMs, "suite-timing.config.defaultBudgetMs");
    fsx.assertPositiveInt(ctx.config.lookback, "suite-timing.config.lookback");
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var severity = cfg.severity;
    if (["error", "warn", "info", "off"].indexOf(severity) === -1) {
      throw new Error("suite-timing: severity must be error|warn|info|off, got " +
        JSON.stringify(severity));
    }
    var reportsDir = path.join(ctx.paths.locations.state, "reports");
    var recent = lib.readRecentReports(reportsDir, cfg.lookback);
    if (!recent.reports.length) {
      return {
        status: "skip",
        summary: "no run reports yet — timing budgets judge persisted runs",
        metrics: { reports: 0 },
        findings: []
      };
    }
    var budgets = cfg.budgets || {};
    function budgetFor(name) {
      return typeof budgets[name] === "number" ? budgets[name] : cfg.defaultBudgetMs;
    }
    var measured = recent.records.map(lib.toMeasured);
    var stats = lib.analyzeMeasured(measured.filter(Boolean), budgetFor);

    /* Severity "off" generates no findings at all: an off-vocabulary
       "off"-severity finding must never exist, even locally (the slow-tail
       count still rides along in the metrics). */
    var findings = severity === "off" ? [] : stats.slowTail.map(function (entry) {
      return {
        /* A report-level verdict: the file field anchors the newest report
           read (the test-stats TS2/TS3 shape — a finding's file is a file,
           never a plugin name); the plugin judged rides in symbol. */
        type: "suite-timing", checkId: "ST1", severity: severity,
        file: recent.reports[0].file, line: 0, symbol: entry.name,
        evidence: entry.durationMs + "ms > " + entry.budgetMs + "ms budget (" +
          entry.overBudgetMs + "ms over, " + entry.sharePct + "% of run)",
        verdict: "over budget"
      };
    });

    var summary = stats.measured + " plugin(s) over " + recent.reports.length +
      " report(s): median " + stats.medianMs + "ms, p95 " + stats.p95Ms +
      "ms, slow tail " + stats.slowTail.length;
    if (findings.length) {
      summary = findings.length + " over budget — " + summary;
    }
    if (summary.length > 400) summary = summary.slice(0, 397) + "…";

    var fatal = findings.filter(function (f) { return f.severity === "error"; });
    return {
      status: fatal.length ? "fail" : "pass",
      summary: summary,
      metrics: {
        reports: recent.reports.length,
        measured: stats.measured,
        medianMs: stats.medianMs,
        p90Ms: stats.p90Ms,
        p95Ms: stats.p95Ms,
        slowTail: stats.slowTail.length
      },
      findings: findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
