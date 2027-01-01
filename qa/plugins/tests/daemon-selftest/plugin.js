"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/daemon-selftest/plugin.js — the daemon decisions, pinned.

   The daemon itself is a bin (a sync-hook harness run never yields to
   an event loop, so nothing inside verify can BE a daemon); this test
   pins every pure decision it drives with: tick planning and guard
   margins, heartbeat due-ness, the confirmed-death machine (one miss is
   a blip, never a death), settle-retry policy (exit 2 is never
   retried), the singleton startup verdict (only a live other pidfile
   holder refuses), the source-drift verdict machine, and strict config
   normalization.
   ───────────────────────────────────────────────────────────────────────────── */

var tassert = require("../_helpers/tassert.js");
var daemonLib = require("../../../bin/daemon-lib.js");

module.exports = {
  name: "daemon-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Daemon decisions: budgets, heartbeats, confirmed death, settle-retry, singleton, drift, strict config",
  requires: [],
  provides: [],

  init: function () { return {}; },

  run: function () {
    var t = tassert.start();
    var lib = daemonLib;

    /* Tick planning: budget inside the interval, guard margin refuses
       impossible plans. */
    var plan = lib.planTick(900000, 840000, 1000);
    t.eq(plan.deadlineMs, 841000, "deadline is start plus budget");
    t.eq(plan.guardMs, 60000, "guard margin is interval minus budget");
    t.ok(lib.planTick(900000, 900000, 1000).error, "budget >= interval is refused");
    t.ok(!lib.planTick(900000, 840000, 1000).error, "a healthy plan carries no error");

    /* Heartbeat due-ness. */
    t.ok(lib.heartbeatState(100000, 70000, 30000).due, "a beat 30s stale is due");
    t.ok(!lib.heartbeatState(100000, 85000, 30000).due, "a fresh beat is not due");
    t.ok(lib.heartbeatState(100000, 65000, 30000).overdueByMs === 5000,
      "overdue is measured past the heartbeat interval");
    t.ok(lib.heartbeatState(100000, undefined, 30000).due, "a missing beat is due immediately");

    /* Confirmed death: one miss is a blip, never a death. */
    t.eq(lib.confirmDeath([]).verdict, "up", "no beats: up");
    t.eq(lib.confirmDeath([{ ok: true }]).verdict, "up", "healthy beat: up");
    t.eq(lib.confirmDeath([{ ok: true }, { ok: false }]).verdict, "blip", "one miss: blip");
    t.eq(lib.confirmDeath([{ ok: false }, { ok: false }]).verdict, "down", "second consecutive miss: confirmed DOWN");
    t.eq(lib.confirmDeath([{ ok: true }, { ok: false }, { ok: true }]).verdict, "up",
      "a recovered probe resets the miss streak");
    t.eq(lib.confirmDeath([{ ok: false }, { ok: true }, { ok: false }, { ok: false }]).verdict, "down",
      "two consecutive misses after an up: confirmed DOWN");

    /* Settle-retry policy. */
    t.eq(lib.settleRetry({ exitCode: 0, attempts: 1, remainingBudgetMs: 500000 }).action,
      "latch-green", "green latches");
    t.eq(lib.settleRetry({ exitCode: 2, attempts: 1, remainingBudgetMs: 500000 }).action,
      "record", "exit 2 is deterministic — never retried");
    t.eq(lib.settleRetry({ exitCode: 1, attempts: 1, remainingBudgetMs: 500000 }).action,
      "retry", "a red with budget gets one retry");
    t.eq(lib.settleRetry({ exitCode: 1, attempts: 2, remainingBudgetMs: 500000 }).action,
      "record", "the retry budget is one attempt");
    t.eq(lib.settleRetry({ exitCode: 1, attempts: 1, remainingBudgetMs: 100000 }).action,
      "record", "under the retry floor, record instead");
    t.eq(lib.settleRetry({ exitCode: null, signal: "SIGKILL", attempts: 1, remainingBudgetMs: 500000 }).action,
      "crash", "a child without an exit verdict is a crash");

    /* Source-drift verdict machine. */
    t.eq(lib.driftVerdict({ preSyntaxOk: false, beforeFp: "x", afterFp: "x" }).action,
      "skip", "broken mid-edit source skips the tick (never adopted)");
    t.eq(lib.driftVerdict({ preSyntaxOk: true, beforeFp: "x", afterFp: "y" }).action,
      "wait-pass", "mid-pass drift discards the verdict");
    t.eq(lib.driftVerdict({ preSyntaxOk: true, beforeFp: "x", afterFp: "x" }).action,
      "run", "a clean pass runs");

    /* Budget guard. */
    t.eq(lib.budgetGuard(100, 200), "ok", "inside the box");
    t.eq(lib.budgetGuard(201, 200), "exceeded", "past the box");

    /* Singleton startup verdict: only a LIVE OTHER pidfile holder refuses
       — a dead holder is reclaimed as stale, and our own pid, an absent
       record, or a garbage record all take the file. */
    t.eq(lib.singletonVerdict({ pid: 4242 }, 111, function () { return true; }),
      { action: "refuse", holderPid: 4242 },
      "a live other pidfile holder refuses startup");
    t.eq(lib.singletonVerdict({ pid: 4242 }, 111, function () { return false; }),
      { action: "take", stale: true },
      "a dead holder is taken as a stale pidfile (reclaimed, never worshiped)");
    t.eq(lib.singletonVerdict({ pid: 111 }, 111, function () { return true; }).action,
      "take", "our own pid in the file takes it (a daemon never refuses itself)");
    t.eq(lib.singletonVerdict(null, 111, function () { return true; }),
      { action: "take", stale: false }, "no holder record takes clean");
    t.eq(lib.singletonVerdict({ oops: 1 }, 111, function () { return true; }),
      { action: "take", stale: false }, "a garbage holder record takes clean");

    /* Strict config normalization. */
    var ok = lib.normalizeDaemonConfig({ intervalMs: 900000, passBudgetMs: 840000, heartbeatMs: 30000 });
    t.ok(ok.config && ok.config.intervalMs === 900000, "valid daemon config normalizes");
    var bad1 = lib.normalizeDaemonConfig({ intervalMs: 900000, nope: 1 });
    t.ok(!!bad1.errors, "unknown daemon config keys are refused");
    var bad2 = lib.normalizeDaemonConfig({ intervalMs: 900000, passBudgetMs: 950000 });
    t.ok(!!bad2.errors, "budget without a guard margin is refused");
    var bad3 = lib.normalizeDaemonConfig({ intervalMs: 100 });
    t.ok(!!bad3.errors, "sub-second intervals are refused");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
