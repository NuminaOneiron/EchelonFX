"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/test-stats-selftest/plugin.js — the trend ring and
   the regressions-only compare, pinned.

   The belt reader's per-report plugin-status counts and scope
   fingerprints (end-to-end over staged reports), toRow's runId
   contract, the ring's dedup, cap, eviction and corrupt-tolerance
   grammar, and the TS2/TS3 truth table: strictly-over duration
   regressions with 0.1-precision evidence, improvements and
   at-threshold deltas silent, pass-count regressions on strictly fewer
   passed, scope mismatches and legacy scope-less rows never compared,
   and a single row never a comparison.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var path = require("path");
var testStatsLib = require("../../tools/test-stats/lib.js");
var suiteTimingLib = require("../../tools/suite-timing/lib.js");

module.exports = {
  name: "test-stats-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Trend gate invariants: belt counts + scopes, toRow, ring dedup/cap/eviction, corrupt ring, TS2/TS3",
  requires: ["test-stats", "suite-timing", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var slot = slotctx.openSlot(ctx, "test-stats-selftest");

    /* A ring-row fixture with the fields the tool persists. */
    function rowOf(runId, durationMs, passed) {
      return {
        runId: runId, finishedAt: "2026-04-01T00:00:00Z", durationMs: durationMs,
        passed: passed, failed: 0, skipped: 0
      };
    }

    /* ── The belt reader counts (end-to-end over staged reports) ────────── */
    var reportsDir = path.join(slot, "reports");
    slotctx.writeFixtures(reportsDir, {
      "run-1.json": JSON.stringify({
        harness: { runId: "b1", finishedAt: "2026-03-01T00:00:00Z", durationMs: 5000 },
        plugins: [
          { name: "p1", status: "pass", phases: { run: { status: "ok", ms: 10 } } },
          { name: "p2", status: "pass", phases: { run: { status: "ok", ms: 10 } } },
          { name: "p3", status: "fail", phases: { run: { status: "ok", ms: 10 } } },
          { name: "p4", status: "skip", phases: { run: { status: "ok", ms: 10 } } },
          { name: "p5", phases: { run: { status: "ok", ms: 10 } } }
        ]
      }),
      "run-2.json": JSON.stringify({
        harness: { runId: "b2", finishedAt: "2026-03-02T00:00:00Z", durationMs: 6000 },
        plugins: [
          { name: "q1", status: "error", phases: { run: { status: "ok", ms: 10 } } },
          { name: "q2", phases: { run: { status: "ok", ms: 10 } } }
        ]
      })
    });
    var read = suiteTimingLib.readRecentReports(reportsDir, 5);
    t.eq([read.reports[1].passed, read.reports[1].failed, read.reports[1].skipped], [2, 1, 1],
      "the belt reader counts plugin statuses pass/fail/skip per report");
    t.eq([read.reports[0].passed, read.reports[0].failed, read.reports[0].skipped], [0, 0, 0],
      "other statuses and status-less entries count nowhere");
    t.ok(typeof read.reports[0].scope === "string" && read.reports[0].scope.length > 0 &&
      read.reports[0].scope !== read.reports[1].scope,
      "the belt reader fingerprints each report's active-plugin scope (different sets → different scopes)");

    /* ── toRow ──────────────────────────────────────────────────────────── */
    t.eq(testStatsLib.toRow({ finishedAt: "x", durationMs: 5, passed: 1, failed: 0, skipped: 0 }),
      null, "toRow drops a meta without a runId");
    t.eq(testStatsLib.toRow({ runId: "r", scope: "abc" }).scope, "abc",
      "toRow carries the scope fingerprint into the ring row");

    /* ── The ring: dedup, cap, eviction, corrupt tolerance ──────────────── */
    var ringPath = path.join(slot, "ring.json");
    var a1 = testStatsLib.appendHistory(ringPath, rowOf("a1", 1000, 10), 10);
    t.eq([a1.appended, a1.history.length], [true, 1], "first append → appended, length 1");
    var before = fs.readFileSync(ringPath, "utf8");
    var a2 = testStatsLib.appendHistory(ringPath, rowOf("a1", 1000, 10), 10);
    t.eq([a2.appended, a2.history.length], [false, 1],
      "the same runId again → not appended, ring unchanged");
    t.eq(fs.readFileSync(ringPath, "utf8"), before,
      "the dedup path never rewrites the ring (repeat runs are byte-stable)");
    var a3 = testStatsLib.appendHistory(ringPath, rowOf("a2", 1200, 9), 10);
    t.eq([a3.appended, a3.history.length, a3.history[a3.history.length - 1].runId],
      [true, 2, "a2"], "a different runId → appended, the newest lands LAST");

    var capPath = path.join(slot, "cap-ring.json");
    var evictedTotal = 0;
    var capRes = null;
    for (var i = 1; i <= 5; i++) {
      capRes = testStatsLib.appendHistory(capPath, rowOf("c" + i, 1000, 10), 3);
      evictedTotal += capRes.evicted;
    }
    t.eq([capRes.history.length, evictedTotal], [3, 2],
      "cap 3 over 5 distinct runs → 3 remain, 2 evicted (count 2)");
    t.eq([capRes.history[0].runId, capRes.history[2].runId], ["c3", "c5"],
      "the 2 oldest (c1, c2) are gone; the newest is the LAST entry");

    slotctx.writeFixtures(slot, { "corrupt.json": "not json" });
    var fixed = testStatsLib.appendHistory(path.join(slot, "corrupt.json"), rowOf("k1", 1000, 5), 5);
    t.eq([fixed.appended, fixed.history.length], [true, 1],
      "a corrupt ring reads as an empty ring — the append never throws");

    /* ── compareRuns: the TS2/TS3 truth table ───────────────────────────── */
    var f2 = testStatsLib.compareRuns(
      { runId: "r1", durationMs: 1000, passed: 100, scope: "full", file: "run-9.json" },
      { runId: "r2", durationMs: 1500, passed: 100, scope: "full", file: "run-10.json" }, 25);
    t.eq(f2, [{
      type: "test-stats", checkId: "TS2", severity: "warn", file: "run-10.json",
      line: 0, symbol: "duration",
      evidence: "Duration +50.0% (prev: 1000ms, curr: 1500ms)", verdict: "regression"
    }], "a strictly-over duration regression fires TS2 with exact evidence");
    t.eq(testStatsLib.compareRuns(
      { durationMs: 1500, passed: 100, scope: "full" },
      { durationMs: 1000, passed: 100, scope: "full" }, 25).length, 0,
      "a FASTER run is an improvement — never a finding");
    t.eq(testStatsLib.compareRuns(
      { durationMs: 0, passed: 10, scope: "full" },
      { durationMs: 1500, passed: 10, scope: "full" }, 25).length, 0,
      "prev.durationMs 0 makes the ratio meaningless — no TS2 verdict");
    t.eq(testStatsLib.compareRuns(
      { durationMs: 1000, passed: 10, scope: "full" },
      { durationMs: 1250, passed: 10, scope: "full" }, 25).length, 0,
      "exactly at the threshold is WITHIN (strictly greater only)");

    var f3 = testStatsLib.compareRuns(
      { runId: "r1", durationMs: 1000, passed: 100, scope: "full", file: "run-9.json" },
      { runId: "r2", durationMs: 1000, passed: 95, scope: "full", file: "run-10.json" }, 25);
    t.eq(f3, [{
      type: "test-stats", checkId: "TS3", severity: "warn", file: "run-10.json",
      line: 0, symbol: "passed",
      evidence: "5 fewer plugins passed (prev: 100, curr: 95)", verdict: "regression"
    }], "strictly fewer passed plugins fire TS3 with exact evidence");
    t.ok(
      testStatsLib.compareRuns({ durationMs: 1000, passed: 100, scope: "full" },
        { durationMs: 1000, passed: 100, scope: "full" }, 25).length === 0 &&
      testStatsLib.compareRuns({ durationMs: 1000, passed: 95, scope: "full" },
        { durationMs: 1000, passed: 100, scope: "full" }, 25).length === 0,
      "equal or growing pass counts never fire TS3");
    t.eq(testStatsLib.compareRuns(null, rowOf("solo", 1000, 5), 25).length, 0,
      "a single row compares against nothing — no findings");

    /* ── compareRuns: scope comparability ────────────────────────────── */
    t.eq(testStatsLib.compareRuns(
      { durationMs: 1000, passed: 100, scope: "full" },
      { durationMs: 1500, passed: 5, scope: "partial" }, 25).length, 0,
      "a partial run is not a full-suite verdict — scope mismatch never compares");
    t.eq(testStatsLib.compareRuns(
      { durationMs: 1000, passed: 100, scope: "full" },
      { durationMs: 1500, passed: 5 }, 25).length, 0,
      "a legacy scope-less row never feeds the compare (missing ≠ any scope)");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
