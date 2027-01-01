"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/bin/daemon-lib.js — the pure decision core of the daemon.

   The daemon is the extension point that DRIVES the harness: a
   standalone process that periodically spawns
   qa/bin/verify.js under a time budget, liveness-heartbeats the whole
   time, classifies outcomes, and never adopts broken state. This module
   is every decision; qa/bin/daemon.js is only the loop plumbing.

   Decisions (all pure, all pinned by daemon-selftest):
   - planTick: budget = interval minus a guard margin — the
     calibration is 840 s of work inside a 900 s tick (a 15-minute tick
     must never run work that can spill into the next tick);
   - heartbeat: a beat is due every heartbeatMs; deadlines are latched
     and truthful (a late writer never moves its own deadline);
   - confirmDeath: one missed beat is a blip, never a death — DOWN is
     confirmed only at the SECOND consecutive missed beat;
   - settleRetry: exit 2 (config/contract refusal) is deterministic and
     is never retried; exit 1 is retried ONCE inside the remaining
     budget after a settle window, else recorded;
   - driftVerdict: mid-pass source drift discards the pass's verdict
     (wait-pass — the results describe a tree that no longer exists);
     a failed pre-flight syntax check skips the tick entirely (a broken
     mid-edit file is never adopted);
   - budgetGuard: elapsed vs the tick's box;
   - singletonVerdict: a pidfile holder that is another LIVE process
     refuses startup; no file, an unreadable file, our own pid, or a
     dead holder is takeable (stale files are reclaimed, never
     worshiped).
   ───────────────────────────────────────────────────────────────────────────── */

var fsx = require("../core/services.js");

var DEFAULTS = {
  intervalMs: 900000,
  /* 15-minute tick. A full pass with the daemon's step budget fits 840 s;
     the 60 s remainder is the guard that keeps a long pass from spilling
     into the next tick. */
  passBudgetMs: 840000,
  heartbeatMs: 30000,
  /* 30 s beats. The liveness file doubles as the external watchdog's
     source of truth (deadline vs wall clock). */
  retry: {
    maxAttempts: 2,
    settleMs: 15000,
    /* A 15 s settle window before the one retry: transient reds (a
       concurrent writer mid-edit, a lock steal in flight) settle; real
       findings reproduce. */
    minBudgetMs: 120000
    /* Below two minutes of remaining budget, a retry cannot complete a
       meaningful pass — record instead. */
  },
  killGraceMs: 5000
};

/* The tick plan. The budget must leave a guard margin inside the
   interval: refusing an impossible plan is better than limping into the
   next tick. */
function planTick(intervalMs, budgetMs, nowMs) {
  var interval = intervalMs || DEFAULTS.intervalMs;
  var budget = budgetMs || DEFAULTS.passBudgetMs;
  if (budget >= interval) {
    return {
      error: "pass budget (" + budget + "ms) must leave a guard" +
        " margin inside the interval (" + interval + "ms)"
    };
  }
  return {
    startAtMs: nowMs,
    deadlineMs: nowMs + budget,
    budgetMs: budget,
    intervalMs: interval,
    guardMs: interval - budget
  };
}

/* Heartbeat due-ness. Overdue is measured against the LAST WRITTEN beat;
   the deadline itself is latched at plan time by the caller and never
   re-derived here. */
function heartbeatState(nowMs, lastBeatMs, heartbeatMs) {
  var every = heartbeatMs || DEFAULTS.heartbeatMs;
  if (typeof lastBeatMs !== "number" || !isFinite(lastBeatMs)) {
    return { due: true, overdueByMs: 0 };
  }
  var delta = nowMs - lastBeatMs;
  return { due: delta >= every, overdueByMs: delta >= every ? delta - every : 0 };
}

/* Confirmed-death machine: beats are the probe results in order. One
   failed probe is a blip; the SECOND consecutive miss confirms DOWN. */
function confirmDeath(beats) {
  if (!beats || !beats.length) return { verdict: "up", missed: 0 };
  var missed = 0;
  for (var i = 0; i < beats.length; i++) {
    if (beats[i] && beats[i].ok) missed = 0;
    else missed++;
  }
  if (missed === 0) return { verdict: "up", missed: 0 };
  if (missed === 1) return { verdict: "blip", missed: 1 };
  return { verdict: "down", missed: missed };
}

/* Settle-retry decision for a finished child. */
function settleRetry(opts) {
  /* opts: {exitCode, attempts, remainingBudgetMs, signal} */
  if (opts.exitCode === 2) {
    return {
      action: "record",
      reason: "exit 2 is a config/contract refusal — deterministic, " +
        "retrying cannot change it"
    };
  }
  if (opts.signal || opts.exitCode === null || typeof opts.exitCode !== "number") {
    return { action: "crash", reason: "child died without an exit verdict" };
  }
  if (opts.exitCode === 0) return { action: "latch-green", reason: "green" };
  var maxAttempts = DEFAULTS.retry.maxAttempts;
  var minBudget = DEFAULTS.retry.minBudgetMs;
  if ((opts.attempts || 1) >= maxAttempts) {
    return { action: "record", reason: "retry budget exhausted" };
  }
  if ((opts.remainingBudgetMs || 0) < minBudget) {
    return { action: "record", reason: "remaining budget " + opts.remainingBudgetMs +
      "ms is under the " + minBudget + "ms retry floor" };
  }
  return { action: "retry", reason: "settle window then one retry" };
}

/* Source-drift verdict machine. before/after are the tree fingerprints
   taken around the child pass; preSyntaxOk is the pre-flight syntax
   gate result (a broken mid-edit file skips the tick). */
function driftVerdict(opts) {
  if (opts.preSyntaxOk === false) {
    return { action: "skip", reason: "source drifted to something that does not parse — never adopted" };
  }
  if (opts.beforeFp && opts.afterFp && opts.beforeFp !== opts.afterFp) {
    return {
      action: "wait-pass",
      reason: "source drifted mid-pass — the verdict describes a" +
        " tree that no longer exists"
    };
  }
  return { action: "run", reason: "clean" };
}

function budgetGuard(elapsedMs, budgetMs) {
  return elapsedMs <= budgetMs ? "ok" : "exceeded";
}

/* Singleton startup verdict from the holder record. holder is the parsed
   payload (or null when absent/unreadable), myPid is the starting
   process, holderAlive is a liveness probe callback. The policy is the
   ONE holder verdict in core/services.js — the daemon singleton and the
   run lock cannot drift. One deliberate adaptation: OUR OWN pid is
   takeable (a re-entry within the same process keeps its state files). */
function singletonVerdict(holder, myPid, holderAlive) {
  if (holder && typeof holder === "object" && typeof holder.pid === "number" &&
      holder.pid === myPid) {
    return { action: "take", stale: false };
  }
  var v = fsx.holderVerdict(
    holder && typeof holder === "object" && typeof holder.pid === "number" ? holder : null,
    null, null, holderAlive);
  if (v.action === "refuse") return { action: "refuse", holderPid: holder.pid };
  return {
    action: "take",
    stale: !!(holder && typeof holder === "object" && typeof holder.pid === "number")
  };
}

/* Strict daemon-config reader: bounds-checked, unknown keys rejected
   (the cron-config discipline: a typo cannot silently disable the
   daemon). */
function normalizeDaemonConfig(raw) {
  var out = {
    intervalMs: DEFAULTS.intervalMs,
    passBudgetMs: DEFAULTS.passBudgetMs,
    heartbeatMs: DEFAULTS.heartbeatMs
  };
  var src = raw || {};
  var errors = [];
  Object.keys(src).forEach(function (k) {
    if (k === "intervalMs" || k === "passBudgetMs" || k === "heartbeatMs") {
      var v = src[k];
      if (typeof v !== "number" || !isFinite(v) || v < 1000) {
        errors.push("daemon." + k + " must be a number >= 1000");
      } else {
        out[k] = v;
      }
    } else {
      errors.push('daemon: unknown key "' + k + '" (allowed: intervalMs, passBudgetMs, heartbeatMs)');
    }
  });
  if (out.passBudgetMs >= out.intervalMs) {
    errors.push("daemon.passBudgetMs must leave a guard margin inside daemon.intervalMs");
  }
  if (errors.length) return { errors: errors };
  return { config: out };
}

module.exports = {
  DEFAULTS: DEFAULTS,
  planTick: planTick,
  heartbeatState: heartbeatState,
  confirmDeath: confirmDeath,
  settleRetry: settleRetry,
  driftVerdict: driftVerdict,
  budgetGuard: budgetGuard,
  singletonVerdict: singletonVerdict,
  normalizeDaemonConfig: normalizeDaemonConfig
};
