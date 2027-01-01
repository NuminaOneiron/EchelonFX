"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/report.js — run reports, retention, and console output.

   Every verify run writes one JSON artifact (stable key order) to
   locations/state/reports/run-<seq>.json and keeps at most report.retention
   of them; how many were rotated is traced in the state counters (an absent
   rotation trace never implies "never rotated"). Console output is plain
   ASCII/unicode, no ANSI dependency — identical on every terminal.

   Exit policy: report writing failures are loud (stderr) but never change
   the run's own exit code — the run verdict is about the plugins.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("./services.js");

function pad(s, n) {
  var out = String(s);
  while (out.length < n) out += " ";
  return out;
}

/* The machine-readable run index: one index.json next to the run reports,
   rebuilt after every write/prune so readers (test-stats, external tooling,
   dashboards) never need to parse the whole history to list it. Capped by
   the same retention that prunes the reports, so it cannot grow past the
   files it describes. Unreadable/foreign JSON files are skipped loudly. */
function rebuildReportIndex(reportsDir) {
  var names = fs.readdirSync(reportsDir)
    .filter(function (n) { return /^run-\d+\.json$/.test(n); })
    .sort(function (a, b) { return parseInt(b.slice(4), 10) - parseInt(a.slice(4), 10); });
  var runs = [];
  names.forEach(function (n) {
    try {
      var r = JSON.parse(fs.readFileSync(path.join(reportsDir, n), "utf8"));
      var h = r && r.harness || {};
      runs.push({
        runId: h.runId || null,
        label: h.label || null,
        harness: h.name || null,
        partial: h.partial === true,
        finishedAt: h.finishedAt || null,
        status: r.aggregate && r.aggregate.status || null,
        counts: r.aggregate && r.aggregate.counts || null,
        specDigest: h.specDigest || null,
        file: n
      });
    } catch (e) {
      process.stderr.write("report-index: skipping unreadable " + n + ": " + e.message + "\n");
    }
  });
  fsx.writeJsonAtomic(path.join(reportsDir, "index.json"), {
    generatedAt: new Date().toISOString(),
    runs: runs
  });
  return runs.length;
}

/* Write the run report, apply retention, trace rotation. Returns the path. */
function writeRunReport(reportsDir, report, retention, state) {
  fsx.ensureDir(reportsDir);
  var seqNum = state && state.data.counters ? state.data.counters.runSeq : 0;
  var file = path.join(reportsDir, "run-" + seqNum + ".json");
  fsx.writeJsonAtomic(file, report);
  var pruned = [];
  if (typeof retention === "number" && isFinite(retention) && retention > 0) {
    var names = fs.readdirSync(reportsDir)
      .filter(function (n) { return /^run-\d+\.json$/.test(n); })
      .sort(function (a, b) { return parseInt(a.slice(4), 10) - parseInt(b.slice(4), 10); });
    while (names.length > retention) {
      var oldest = names.shift();
      try {
        fs.rmSync(path.join(reportsDir, oldest));
        pruned.push(oldest);
      } catch (e) {
        /* no-silent-catch: retention pruning is best-effort, loud on purpose below */
        process.stderr.write("report-retention: could not prune " + oldest + ": " + e.message + "\n");
      }
    }
    if (state && pruned.length) {
      state.data.counters.reportRotated = (state.data.counters.reportRotated || 0) + pruned.length;
    }
  }
  var indexCount = rebuildReportIndex(reportsDir);
  return { file: file, pruned: pruned, indexed: indexCount };
}

/* Keep at most retention run logs; trace rotation in state counters. */
function pruneRunLogs(logsDir, retention, state) {
  if (typeof retention !== "number" || !isFinite(retention) || retention <= 0) return [];
  if (!fsx.isDir(logsDir)) return [];
  var names = fs.readdirSync(logsDir).filter(function (n) { return /^run-.*\.log$/.test(n); }).sort();
  var pruned = [];
  while (names.length > retention) {
    var oldest = names.shift();
    try {
      fs.rmSync(path.join(logsDir, oldest));
      pruned.push(oldest);
    } catch (e) {
      /* no-silent-catch: log retention is best-effort */
      process.stderr.write("log-retention: could not prune " + oldest + ": " + e.message + "\n");
    }
  }
  if (state && pruned.length) {
    state.data.counters.logRotated = (state.data.counters.logRotated || 0) + pruned.length;
  }
  return pruned;
}

/* Human summary of a finished run. */
function printSummary(report, opts) {
  var o = opts || {};
  if (o.json) {
    process.stdout.write(JSON.stringify(report, null, 2) + "\n");
    return;
  }
  if (o.quiet) return;
  var lines = [];
  lines.push("qa harness — run " + report.harness.runId +
    (report.harness.label ? " (label: " + report.harness.label + ")" : ""));
  lines.push("sequence: " + report.sequence.join(" -> "));
  report.plugins.forEach(function (p) {
    var mark = p.status === "pass" ? "✓" : (p.status === "skip" ? "○" : "✗");
    lines.push("  " + mark + " " + pad(p.name, 24) + (p.summary || ""));
  });
  var c = report.aggregate.counts;
  lines.push("aggregate: " + report.aggregate.status.toUpperCase() +
    " — " + c.pass + " pass · " + c.fail + " fail · " + c.skip + " skip · " + c.error + " error");
  if (report.reportFile) lines.push("report: " + report.reportFile);
  process.stdout.write(lines.join("\n") + "\n");
}

/* Planned sequence listing for --plan / init output. */
function printPlan(plan, skipped, opts) {
  var o = opts || {};
  if (o.json) {
    process.stdout.write(JSON.stringify({
      plan: plan.map(function (p) {
        return { name: p.name, kind: p.kind, priority: p.priority, requires: p.requires };
      }),
      skipped: skipped
    }, null, 2) + "\n");
    return;
  }
  if (o.quiet) return;
  var lines = [];
  lines.push("planned sequence (" + plan.length + " active, " + skipped.length + " skipped):");
  plan.forEach(function (p, i) {
    lines.push("  " + (i + 1) + ". " + pad(p.name, 24) + p.kind + " p" + p.priority +
      (p.requires && p.requires.length ? "  requires: " + p.requires.join(",") : ""));
  });
  skipped.forEach(function (s) {
    lines.push("  - " + pad(s.name, 24) + "skip (" + s.reason + ")");
  });
  process.stdout.write(lines.join("\n") + "\n");
}

module.exports = {
  writeRunReport: writeRunReport,
  pruneRunLogs: pruneRunLogs,
  printSummary: printSummary,
  printPlan: printPlan,
  pad: pad
};
