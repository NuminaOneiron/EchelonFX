"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/suite-timing/lib.js — the slow-tail read model over the
   harness's own run reports.

   Per-suite duration budgets as a deterministic READ MODEL over
   persisted data (never a live measurement — a timing verdict must be
   reproducible from the report it read). The universal harness reads its
   own JSON run reports (every plugin's per-phase durations are recorded
   by the harness manager).

   Contracts:
     - A record is MEASURED iff name is a non-empty string AND durationMs
       is a finite number >= 0; everything else is UNMEASURED (counted
       honestly, excluded from stats — a corrupt record cannot bust a
       budget).
     - Duplicate names: LAST occurrence wins.
     - median: odd count → the exact middle; even → the rounded mean of
       the two middles.
     - p90/p95: nearest-rank on the sorted-ascending durations.
     - Slow tail: measured entries with durationMs STRICTLY > budget
       (== budget is within), sorted duration desc then name asc; each
       entry carries sharePct (0.1 precision) and overBudgetMs.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");

/* Pure: normalize a plugin record from a run report into a measured row.
   The plugin's cost is the sum of its recorded phase durations (init,
   run, verify, finalize, cleanup — the whole managed lifecycle). */
function toMeasured(pluginEntry) {
  if (!pluginEntry || typeof pluginEntry.name !== "string" || !pluginEntry.name) return null;
  var total = 0;
  var seen = false;
  var phases = pluginEntry.phases || {};
  Object.keys(phases).sort().forEach(function (hook) {
    var ms = phases[hook] && phases[hook].ms;
    if (typeof ms === "number" && isFinite(ms) && ms >= 0) {
      total += ms;
      seen = true;
    }
  });
  return seen ? { name: pluginEntry.name, durationMs: Math.round(total) } : null;
}

/* Pure: the read model over measured rows. budgetFor(name) resolves the
   per-suite budget (default budget when none configured). */
function analyzeMeasured(measured, budgetFor) {
  var rows = [];
  var byName = {};
  measured.forEach(function (m) {
    if (!m) return;
    byName[m.name] = m; /* last occurrence wins */
  });
  Object.keys(byName).sort().forEach(function (n) { rows.push(byName[n]); });
  var sorted = rows.map(function (r) { return r.durationMs; }).sort(function (a, b) { return a - b; });

  function nearestRank(p) {
    if (!sorted.length) return 0;
    var idx = Math.ceil((p / 100) * sorted.length) - 1;
    if (idx < 0) idx = 0;
    if (idx >= sorted.length) idx = sorted.length - 1;
    return sorted[idx];
  }

  var median = 0;
  if (sorted.length) {
    if (sorted.length % 2 === 1) median = sorted[(sorted.length - 1) / 2];
    else median = Math.round((sorted[sorted.length / 2 - 1] + sorted[sorted.length / 2]) / 2);
  }

  var totalMs = 0;
  sorted.forEach(function (d) { totalMs += d; });

  var slow = rows.filter(function (r) { return r.durationMs > budgetFor(r.name); });
  slow.sort(function (a, b) {
    if (b.durationMs !== a.durationMs) return b.durationMs - a.durationMs;
    return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
  });
  slow = slow.map(function (r) {
    return {
      name: r.name,
      durationMs: r.durationMs,
      budgetMs: budgetFor(r.name),
      overBudgetMs: r.durationMs - budgetFor(r.name),
      sharePct: totalMs ? Math.round((r.durationMs / totalMs) * 1000) / 10 : 0
    };
  });

  return {
    measured: rows.length,
    totalMs: totalMs,
    medianMs: median,
    p90Ms: nearestRank(90),
    p95Ms: nearestRank(95),
    slowTail: slow
  };
}

/* Per-report plugin outcome counts: an entry whose top-level status is
   exactly "pass", "fail", or "skip" counts toward that bucket; any other
   status (or none at all — phases recorded but the plugin never finished)
   counts nowhere. */
function countByStatus(plugins) {
  var counts = { passed: 0, failed: 0, skipped: 0 };
  (plugins || []).forEach(function (p) {
    if (!p) return;
    if (p.status === "pass") counts.passed += 1;
    else if (p.status === "fail") counts.failed += 1;
    else if (p.status === "skip") counts.skipped += 1;
  });
  return counts;
}

/* The report's scope fingerprint: a sha1 over the sorted names of the
   plugins that were ACTIVE in that run (status !== "skip"). A partial
   run (--only, standalone) has a different active set than a full run —
   the fingerprint is how trend consumers refuse to compare verdicts
   across scopes (a subset run is not a full-suite verdict). */
function scopeOf(plugins) {
  var active = [];
  (plugins || []).forEach(function (p) {
    if (p && p.name && p.status !== "skip") active.push(p.name);
  });
  active.sort();
  return fsx.sha1String(active.join("\n"));
}

/* Read the newest N run reports (newest seq first) from the reports dir,
   flatten their plugin entries into records, and give each report meta the
   plugin outcome counts (passed/failed/skipped — the belt the trend tools
   read run totals from) plus the scope fingerprint (which active-plugin
   set the run judged). */
function readRecentReports(reportsDir, lookback) {
  if (!fsx.isDir(reportsDir)) return { reports: [], records: [] };
  var names = fs.readdirSync(reportsDir)
    .filter(function (n) { return /^run-\d+\.json$/.test(n); })
    .sort(function (a, b) {
      return parseInt(b.slice(4, b.length - 5), 10) - parseInt(a.slice(4, a.length - 5), 10);
    })
    .slice(0, lookback || 1);
  var records = [];
  var metas = [];
  names.forEach(function (n) {
    var res = fsx.readJsonTolerant(path.join(reportsDir, n));
    if (!res.ok) return;
    var report = res.value;
    var counts = countByStatus(report.plugins);
    metas.push({
      file: n,
      runId: report.harness && report.harness.runId,
      finishedAt: report.harness && report.harness.finishedAt,
      durationMs: report.harness && report.harness.durationMs,
      passed: counts.passed,
      failed: counts.failed,
      skipped: counts.skipped,
      scope: scopeOf(report.plugins)
    });
    (report.plugins || []).forEach(function (p) { records.push(p); });
  });
  return { reports: metas, records: records };
}

module.exports = {
  toMeasured: toMeasured,
  analyzeMeasured: analyzeMeasured,
  readRecentReports: readRecentReports
};
