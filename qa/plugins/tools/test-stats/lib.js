"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/test-stats/lib.js — the trend ring and the
   regressions-only compare.

   The trend ring over the harness's own persisted run reports: rows are
   report metas normalized by toRow, the ring is a capped newest-LAST
   array with runId dedup and atomic writes, and compareRuns flags
   REGRESSIONS ONLY — a faster run is an improvement, never a finding.

   Contracts:
     - toRow: a meta without a runId is not a run verdict — dropped.
     - appendHistory: a corrupt or missing ring reads as an empty ring;
       the LAST entry's runId dedups a re-append (appended:false, NO
       write — repeat runs stay byte-stable); a single row or an array of
       rows extends the ring with one read and (only if anything changed)
       one atomic write; the trim counts every entry evicted past the cap.
     - Scope comparability (filtered-run honesty): a partial run
       (--only, standalone) is not a full-suite verdict, so TS2/TS3
       fire only between rows whose ACTIVE plugin sets are identical
       (the scope fingerprint from the report reader belt).
       Rows recorded before the fingerprint existed carry none — a
       missing scope is never equal to one, so legacy rows never feed
       the compare.
     - TS2 DURATION_REGRESSION (warn): prev.durationMs > 0 AND the
       percent delta STRICTLY over the threshold (== threshold is
       within).
     - TS3 PASS_REGRESSION (warn): the newer run passed fewer plugins.
   ───────────────────────────────────────────────────────────────────────────── */

var fsx = require("../../../core/services.js");

/* Pure: normalize one report meta into a ring row. */
function toRow(meta) {
  if (!meta || meta.runId === undefined || meta.runId === null) return null;
  return {
    runId: meta.runId,
    finishedAt: meta.finishedAt,
    durationMs: meta.durationMs,
    passed: meta.passed,
    failed: meta.failed,
    skipped: meta.skipped,
    scope: meta.scope
  };
}

/* Extend the capped ring with one row OR an array of rows (newest-LAST).
   One read, N appends, one cap-trim, one atomic write — and the write
   happens only when the ring changed. Returns {appended, evicted,
   history}: appended is a boolean for a single row and the appended-row
   COUNT for an array. The dedup compares the LAST entry's runId only
   (re-running over the same newest report is the same run, not a new
   one) — applied per row against the current ring tail. */
function appendHistory(historyPath, row, cap) {
  var res = fsx.readJsonTolerant(historyPath);
  var history = res.ok && Array.isArray(res.value) ? res.value : [];
  var isBatch = Array.isArray(row);
  var batch = isBatch ? row : [row];
  var added = 0;
  batch.forEach(function (one) {
    if (!one) return;
    var tail = history.length ? history[history.length - 1] : null;
    if (tail && tail.runId === one.runId) return; /* the same newest run */
    history.push(one);
    added++;
  });
  var appended = isBatch ? added : added > 0;
  if (added === 0) return { appended: appended, evicted: 0, history: history };
  var evicted = 0;
  if (history.length > cap) {
    evicted = history.length - cap;
    history = history.slice(history.length - cap);
  }
  fsx.writeJsonAtomic(historyPath, history);
  return { appended: appended, evicted: evicted, history: history };
}

/* Pure: compare the older row (prev) against the newer row (curr).
   Same-scope rows only — a partial run is not a full-suite verdict, so
   rows whose scope fingerprints differ (or are missing) return no
   verdict at all. REGRESSIONS ONLY: TS2 fires when the duration grew
   strictly over the threshold percent (prev.durationMs 0 makes the
   ratio meaningless — no verdict); TS3 fires when the newer run passed
   fewer plugins. Findings cite the newer report's file name when the
   rows carry one. */
function compareRuns(prev, curr, regressionPct) {
  var out = [];
  if (!prev || !curr) return out;
  if (prev.scope === undefined || prev.scope !== curr.scope) return out;
  var deltaPct = ((curr.durationMs - prev.durationMs) / prev.durationMs) * 100;
  if (prev.durationMs > 0 && deltaPct > regressionPct) {
    out.push({
      type: "test-stats", checkId: "TS2", severity: "warn",
      file: curr.file || "", line: 0, symbol: "duration",
      evidence: "Duration +" + deltaPct.toFixed(1) + "% (prev: " + prev.durationMs +
        "ms, curr: " + curr.durationMs + "ms)",
      verdict: "regression"
    });
  }
  if (curr.passed < prev.passed) {
    out.push({
      type: "test-stats", checkId: "TS3", severity: "warn",
      file: curr.file || "", line: 0, symbol: "passed",
      evidence: (prev.passed - curr.passed) + " fewer plugins passed (prev: " +
        prev.passed + ", curr: " + curr.passed + ")",
      verdict: "regression"
    });
  }
  return out;
}

module.exports = {
  toRow: toRow,
  appendHistory: appendHistory,
  compareRuns: compareRuns
};
