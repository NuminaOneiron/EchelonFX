"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/test-stats/plugin.js — the run-over-run trend gate.

   A temporal read model over the harness's own persisted run reports:
   each report's totals (duration, pass/fail/skip counts) extend a
   capped, deduplicated history ring, and the last TWO ring rows are
   compared — REGRESSIONS ONLY. Where suite-timing judges one run's
   per-plugin budgets (the spatial view), this judges run-over-run drift
   (the temporal view). TS2 (duration) and TS3 (passed count) are warns:
   durations vary by host, load, and cache warmth, so a trend finding is
   a prompt to look, not a gate that fails the run (a deliberate
   informational posture, kept as data).

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 472).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var suiteTimingLib = require("../suite-timing/lib.js");
var lib = require("./lib.js");

/* Seconds with one decimal for summaries (218000ms reads "218s"). */
function fmtSeconds(ms) {
  return (Math.round(ms / 100) / 10) + "s";
}

module.exports = {
  name: "test-stats",
  kind: "tool",
  version: "1.0.0",
  description: "Run-over-run trend over run reports: capped history ring + regressions-only compare (TS2/TS3)",
  requires: [],
  provides: ["test-stats"],
  cli: {
    options: [
      { name: "regression", type: "value", target: "regressionPct", parse: "number",
        description: "duration regression threshold in percent (strictly over fires TS2)" },
      { name: "lookback", type: "value", target: "lookback", parse: "int",
        description: "how many recent run reports to read" },
      { name: "history-cap", type: "value", target: "historyCap", parse: "int",
        description: "history ring retention bound (the newest N runs)" }
    ]
  },

  init: function (ctx) {
    var cfg = ctx.config;
    fsx.assertPositiveInt(cfg.historyCap, "test-stats.config.historyCap");
    fsx.assertPositiveInt(cfg.lookback, "test-stats.config.lookback");
    if (typeof cfg.regressionPct !== "number" || !isFinite(cfg.regressionPct) ||
        cfg.regressionPct <= 0) {
      throw new Error("test-stats.config.regressionPct must be a finite positive number, got: " +
        JSON.stringify(cfg.regressionPct));
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var reportsDir = path.join(ctx.paths.locations.state, "reports");
    var recent = suiteTimingLib.readRecentReports(reportsDir, cfg.lookback);
    if (!recent.reports.length) {
      return {
        status: "skip",
        summary: "no run reports yet — trend analysis judges persisted runs",
        metrics: { runs: 0 },
        findings: []
      };
    }

    /* The reader is newest-first; the ring appends oldest-first so the
       newest run lands LAST. Each row keeps its source report's file
       name — findings cite the newer report. */
    var rows = [];
    recent.reports.slice().reverse().forEach(function (meta) {
      var row = lib.toRow(meta);
      if (!row) return;
      row.file = meta.file;
      rows.push(row);
    });

    /* The per-plugin state convention: the ring lives under the state
       location's plugins subtree. */
    var historyPath = path.join(ctx.paths.locations.state, "plugins", "test-stats", "history.json");
    fsx.ensureDir(path.dirname(historyPath));
    var existing = fsx.readJsonTolerant(historyPath);
    var ring = existing.ok && Array.isArray(existing.value) ? existing.value : [];
    /* Only not-yet-recorded runs extend the ring: a re-run over the same
       window must neither grow it nor rewrite it (byte-stable). The whole
       batch extends the ring in ONE appendHistory call — one read, one
       cap-trim, one atomic write. */
    var recorded = {};
    ring.forEach(function (entry) {
      if (entry && entry.runId !== undefined) recorded[entry.runId] = true;
    });
    var fresh = rows.filter(function (row) { return !recorded[row.runId]; });
    if (fresh.length) {
      ring = lib.appendHistory(historyPath, fresh, cfg.historyCap).history;
    }

    if (ring.length < 2) {
      return {
        status: "pass",
        summary: ring.length + " run" + (ring.length === 1 ? "" : "s") +
          " recorded — trend comparison needs two",
        metrics: { runs: ring.length },
        findings: []
      };
    }

    var prev = ring[ring.length - 2];
    var curr = ring[ring.length - 1];
    var findings = lib.compareRuns(prev, curr, cfg.regressionPct);
    var comparable = prev.scope !== undefined && prev.scope === curr.scope;

    var latestPassed = typeof curr.passed === "number" ? curr.passed : 0;
    var latestFailed = typeof curr.failed === "number" ? curr.failed : 0;
    var latestDurationMs = typeof curr.durationMs === "number" ? curr.durationMs : 0;
    var durationDeltaPct = 0;
    if (comparable && typeof prev.durationMs === "number" && prev.durationMs > 0 &&
        typeof curr.durationMs === "number") {
      durationDeltaPct = Math.round(
        (((curr.durationMs - prev.durationMs) / prev.durationMs) * 100) * 10) / 10;
    }

    var summary;
    if (findings.length) {
      var byCheck = {};
      findings.forEach(function (f) { byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1; });
      var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
      summary = ring.length + " runs in history — " + findings.length +
        " regression finding(s): " + parts.join(", ");
    } else if (!comparable) {
      summary = ring.length + " runs in history — latest " + latestPassed + " pass / " +
        latestFailed + " fail (" + fmtSeconds(latestDurationMs) +
        "); no trend compare (scope changed between the last two runs)";
    } else {
      summary = ring.length + " runs in history — latest " + latestPassed + " pass / " +
        latestFailed + " fail (" + fmtSeconds(latestDurationMs) + "), no regressions";
    }
    if (summary.length > 400) summary = summary.slice(0, 397) + "…";

    return {
      status: "pass",
      summary: summary,
      metrics: {
        runs: ring.length,
        comparable: comparable ? 1 : 0,
        latestPassed: latestPassed,
        latestFailed: latestFailed,
        latestDurationMs: latestDurationMs,
        durationDeltaPct: durationDeltaPct
      },
      findings: findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
