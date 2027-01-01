"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/suite-timing-selftest/plugin.js — the slow-tail read
   model, pinned.

   The MEASURED contract, last-wins dedup, median/p90/p95 nearest-rank
   grammar, the strictly-greater slow tail with its ordering and shares,
   and the report reader over persisted run reports.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var lib = require("../../tools/suite-timing/lib.js");

module.exports = {
  name: "suite-timing-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Suite-timing invariants: MEASURED contract, percentiles, strict slow tail, report reading",
  requires: ["suite-timing", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();

    /* ── The MEASURED contract ──────────────────────────────────────────── */
    t.ok(lib.toMeasured({ name: "a", phases: { run: { status: "ok", ms: 120 } } }),
      "a phase-duration record is measured");
    t.eq(lib.toMeasured({ name: "a", phases: { run: { status: "ok", ms: 120 } } }).durationMs, 120,
      "the duration is the phase sum");
    t.eq(lib.toMeasured({
      name: "a", phases: {
        init: { status: "ok", ms: 10 }, run: { status: "ok", ms: 100 },
        cleanup: { status: "ok", ms: 5 }
      }
    }).durationMs, 115, "all phases sum (the whole managed lifecycle)");
    t.eq(lib.toMeasured({ name: "a", phases: {} }), null,
      "no phases recorded: unmeasured");
    t.eq(lib.toMeasured({ name: "", phases: { run: { status: "ok", ms: 5 } } }), null,
      "an empty name is unmeasured");
    t.eq(lib.toMeasured({ name: "a", phases: { run: { status: "ok", ms: -3 } } }), null,
      "a negative duration is unmeasured");
    t.eq(lib.toMeasured({ name: "a", phases: { run: { status: "ok", ms: Infinity } } }), null,
      "an infinite duration is unmeasured");

    /* ── Percentiles + slow tail ────────────────────────────────────────── */
    var rows = [
      { name: "slow", durationMs: 900 },
      { name: "mid", durationMs: 400 },
      { name: "fast", durationMs: 100 },
      { name: "dup", durationMs: 999 }
    ];
    var stats = lib.analyzeMeasured(rows, function () { return 500; });
    t.eq(stats.measured, 4, "every measured row counts");
    t.eq(stats.medianMs, 650, "even-count median is the rounded mean of the middles");
    t.eq(stats.p90Ms, 999, "p90 is nearest-rank on ascending durations");
    t.eq(stats.p95Ms, 999, "p95 is nearest-rank");
    t.eq(stats.slowTail.length, 2, "only strictly-over-budget rows are the tail");
    t.ok(stats.slowTail.every(function (e) { return e.durationMs > 500; }),
      "== budget is WITHIN budget (strictly greater only)");
    t.eq(stats.slowTail.map(function (e) { return e.name; }), ["dup", "slow"],
      "the tail sorts duration desc");
    t.ok(stats.slowTail[0].overBudgetMs === 499, "overBudgetMs is the excess");
    t.ok(stats.slowTail[0].sharePct > 0, "shares carry 0.1 precision");

    var even = lib.analyzeMeasured(
      [{ name: "a", durationMs: 100 }, { name: "b", durationMs: 200 }],
      function () { return 50; });
    t.eq(even.medianMs, 150, "the two-middle mean rounds (150 from 100/200)");

    var lastWins = lib.analyzeMeasured(
      [{ name: "a", durationMs: 100 }, { name: "a", durationMs: 300 }],
      function () { return 50; });
    t.eq(lastWins.measured, 1, "duplicate names collapse (last wins)");
    t.eq(lastWins.medianMs, 300, "the LAST occurrence's duration is the row");

    var perSuite = lib.analyzeMeasured(
      [{ name: "costly", durationMs: 900 }, { name: "cheap", durationMs: 600 }],
      function (name) { return name === "costly" ? 1000 : 500; });
    t.eq(perSuite.slowTail.length, 1,
      "per-name budgets judge each row against its own budget");
    t.eq(perSuite.slowTail[0].name, "cheap", "the over-budget row is the cheap-budgeted one");

    /* ── The report reader ──────────────────────────────────────────────── */
    var slot = slotctx.openSlot(ctx, "suite-timing-selftest");
    var reportsDir = path.join(slot, "reports");
    slotctx.writeFixtures(reportsDir, {
      "run-1.json": JSON.stringify({
        harness: { runId: "r1", finishedAt: "2026-01-01T00:00:00Z", durationMs: 1000 },
        plugins: [
          { name: "alpha", status: "pass", phases: { run: { status: "ok", ms: 10 } } },
          { name: "beta", status: "skip", phases: { run: { status: "ok", ms: 20 } } }
        ]
      }),
      "run-2.json": JSON.stringify({
        harness: { runId: "r2", finishedAt: "2026-01-02T00:00:00Z", durationMs: 2000 },
        plugins: [{ name: "gamma", phases: { run: { status: "ok", ms: 30 } } }]
      }),
      "stray.txt": "not a report"
    });
    var only1 = lib.readRecentReports(reportsDir, 1);
    t.eq(only1.reports.length, 1, "lookback 1 reads only the newest report");
    t.eq(only1.reports[0].runId, "r2", "the newest report is run-2 (numeric order)");
    t.eq(only1.records.length, 1, "only its plugins are records");
    var both = lib.readRecentReports(reportsDir, 5);
    t.eq(both.reports.length, 2, "lookback covers older reports");
    t.eq(both.records.length, 3, "every plugin entry is a record");
    t.eq(both.reports[1].passed, 1,
      "the metas carry plugin-status counts (run-1: one entry passed)");
    t.eq(both.reports[1].skipped, 1,
      "a top-level skip status counts (the phases' ok status does not)");
    t.eq([only1.reports[0].passed, only1.reports[0].failed, only1.reports[0].skipped], [0, 0, 0],
      "entries without a top-level status count nowhere (run-2)");

    t.eq(lib.readRecentReports(path.join(slot, "missing"), 1).reports.length, 0,
      "a missing reports dir is an empty read (skip state, not an error)");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
