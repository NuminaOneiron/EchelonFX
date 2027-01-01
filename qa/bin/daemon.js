#!/usr/bin/env node
"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/bin/daemon.js — the daemon loop, standalone.

   The extension point that drives the harness: a
   long-running process whose every tick spawns one full verify pass
   under a budget, heartbeats throughout, and journals every decision.
   Its decision core is qa/bin/daemon-lib.js (pure, selftest-pinned).

   Per tick:
     1. plan (budget inside the interval; refuse impossible plans);
     2. pre-flight: fingerprint the harness tree; on drift, run the
        syntax gate as a pre-check — broken mid-edit sources skip the
        tick (never adopted), valid new sources proceed;
     3. spawn the pass; heartbeat every beat while it runs; a pass past
        its deadline is SIGTERMed (then SIGKILLed after grace) and
        recorded as a budget timeout;
     4. classify: exit 2 is journaled as a refusal (deterministic, never
        retried); exit 1 gets ONE settle-retry inside the remaining
        budget; a green is latched; a mid-pass fingerprint change
        discards the verdict (wait-pass) — a crashed child feeds the
        confirmed-death machine (2 consecutive misses dump a full
        death-snapshot);
     5. journal everything (JSONL, single rotation) under
        locations/state/daemon/.

   Usage:  node qa/bin/daemon.js [--once] [--quiet] [--json] [--help]
   --once runs a single tick and exits (CI/cron-friendly). One daemon
   per state location (pidfile-guarded — a live holder refuses startup).
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var cp = require("child_process");
var fsx = require("../core/services.js");
var configLib = require("../core/config.js");
var harnessLib = require("../core/harness.js");
var cliLib = require("../core/cli.js");
var daemonLib = require("./daemon-lib.js");

var SPECS = { once: "flag", quiet: "flag", json: "flag", version: "flag", help: "flag" };

var HELP = [
  "qa/bin/daemon.js — the harness driver loop.",
  "",
  "Usage:",
  "  node qa/bin/daemon.js [--once] [--quiet] [--json]",
  "",
  "Reads the daemon section of qa.json (intervalMs, passBudgetMs,",
  "heartbeatMs; unknown keys are rejected). State and journal live under",
  "locations/state/daemon/. Single instance per state location:",
  "a live pidfile holder refuses startup (stale files are reclaimed).",
  "--json prints one JSON object per tick outcome. Exit codes:",
  "0 clean stop · 1 fatal/occupied · 2 usage.",
  "",
  "Configured via qa.json:",
  "  \"daemon\": { \"intervalMs\": 900000, \"passBudgetMs\": 840000, \"heartbeatMs\": 30000 }"
].join("\n");

function main() {
  var parsed = fsx.parseArgs(process.argv.slice(2), SPECS);
  if (parsed.errors.length) {
    parsed.errors.forEach(function (e) { process.stderr.write("qa daemon: " + e + "\n"); });
    process.exit(2);
  }
  if (parsed.flags.help) {
    process.stdout.write(HELP + "\n");
    process.exit(0);
  }

  var qaRoot = path.resolve(__dirname, "..");
  if (parsed.flags.version) {
    process.stdout.write("universal-qa-harness " + cliLib.harnessVersion(qaRoot) + "\n");
    process.exit(0);
  }
  var master = fsx.readJsonTolerant(path.join(qaRoot, "qa.json"));
  if (!master.ok) {
    process.stderr.write("qa daemon: qa.json unreadable: " + master.error + "\n");
    process.exit(1);
  }
  /* Same config contract as the harness: unknown keys anywhere refuse
     (exit 2) — before any location resolution can trip on a bad shape. */
  /* Root anchoring layer 2 honored here too: qa.json harness.projectRoot
     wins over the climb, so the dashboard's $PROJECT always matches the
     harness's (relative paths resolve against qa/'s parent). */
  var rawHarness = (master.value || {}).harness || {};
  var cfgRoot = typeof rawHarness.projectRoot === "string" && rawHarness.projectRoot.trim()
    ? rawHarness.projectRoot.trim() : null;
  var macros = { $QA: qaRoot, $PROJECT: cfgRoot
    ? path.resolve(path.dirname(qaRoot), cfgRoot)
    : harnessLib.detectProjectRoot(qaRoot).dir };
  var vMaster = configLib.validateMaster(configLib.expandMacros(master.value || {}, macros));
  if (!vMaster.ok) {
    vMaster.errors.forEach(function (e) { process.stderr.write("qa daemon: " + e + "\n"); });
    process.exit(2);
  }
  var norm = daemonLib.normalizeDaemonConfig((master.value || {}).daemon);
  if (norm.errors) {
    norm.errors.forEach(function (e) { process.stderr.write("qa daemon: " + e + "\n"); });
    process.exit(2);
  }
  var cfg = norm.config;

  /* State lives wherever the master location map put it — the same
     resolution the harness and the dashboard use. */
  var locations = configLib.resolveLocationsMap(
    (master.value || {}).locations,
    macros,
    qaRoot
  );
  var stateDir = path.join(locations.state, "daemon");
  fsx.ensureDir(stateDir);
  var stateFile = path.join(stateDir, "state.json");
  var journalFile = path.join(stateDir, "journal.jsonl");
  var heartbeatFile = path.join(stateDir, "heartbeat.json");

  /* Singleton discipline: one daemon per state location. The holder is an
     mkdir-exclusive lock dir (the same atomic primitive the run lock uses
     — two simultaneous startups cannot both win, unlike a check-then-write
     pidfile), governed by the ONE holder verdict in core/services.js. The
     payload carries pid/token; daemon.pid stays as an operator convenience
     copy (kill $(cat daemon.pid)) and is never consulted for ownership.
     A live other daemon refuses startup cleanly (journal and heartbeat
     must never race); a dead holder's lock is reclaimed; removed on every
     exit we control. */
  var lockDir = path.join(stateDir, "holder.lock");
  var daemonToken = "daemon-" + fsx.nowStamp() + "-" + process.pid + "-" +
    Math.random().toString(36).slice(2, 10);
  var lockRes = fsx.acquireLock(lockDir, {
    token: daemonToken,
    pid: process.pid,
    startedAt: new Date().toISOString(),
    once: !!parsed.flags.once
  }, 0);
  if (!lockRes.ok) {
    var holderPid = lockRes.holder && typeof lockRes.holder.pid === "number"
      ? lockRes.holder.pid : null;
    process.stderr.write("qa daemon: another daemon holds this state location" +
      (holderPid !== null ? " (pid " + holderPid + ")" : "") +
      " (" + lockDir + ") — stop it first\n");
    process.exit(1);
  }
  if (lockRes.stolen) {
    process.stderr.write("qa daemon: reclaimed a stale holder lock (dead predecessor)\n");
  }
  var pidFile = path.join(stateDir, "daemon.pid");
  fsx.writeJsonAtomic(pidFile, {
    pid: process.pid, startedAt: new Date().toISOString(), once: !!parsed.flags.once
  });
  process.on("exit", function () {
    /* Token-guarded lock release plus best-effort pidfile removal — only
       ever of OUR copy (a refused startup never wrote one and must not
       delete the holder's). */
    fsx.releaseLock(lockDir, daemonToken);
    try {
      fs.rmSync(pidFile, { force: true });
    } catch (ePid) {
      /* no-silent-catch: best-effort pidfile removal */
    }
  });

  function loadState() {
    var res = fsx.readJsonTolerant(stateFile);
    if (res.ok && res.value && typeof res.value === "object") return res.value;
    return { deathCounter: 0, lastFingerprint: null, ticks: 0 };
  }
  function saveState(st) {
    fsx.writeJsonAtomic(stateFile, st);
  }
  function journal(entry) {
    /* Single rotation at 1 MB — the journal is evidence, not an archive.
       Key order comes from the core config module (the same sortKeys every
       other JSON writer in the harness uses — one implementation). */
    try {
      if (fsx.pathExists(journalFile) && fs.statSync(journalFile).size > 1048576) {
        fs.renameSync(journalFile, journalFile + ".old");
      }
      fs.appendFileSync(journalFile, JSON.stringify(configLib.sortKeys(entry)) + "\n");
    } catch (e) {
      /* no-silent-catch: best-effort stderr fallback, the loop continues */
      process.stderr.write("daemon-journal: " + e.message + "\n");
    }
  }

  /* The harness-tree fingerprint: sorted (rel, sha) over everything under
     qa/ except the resolved runtime locations that live inside qa/ (the
     same exclusion the harness's own scan derives from the location map —
     runtime state is never code, wherever the map moved it) — the code the
     next pass will execute, vendor bytes included (the daemon must notice
     a corrupted vendor file). */
  function fingerprintHarness() {
    var locExcludes = [];
    Object.keys(locations).sort().forEach(function (k) {
      var rel = path.relative(qaRoot, locations[k]).replace(/\\/g, "/");
      if (!rel || rel === "." || rel === ".." || rel.indexOf("../") === 0 || path.isAbsolute(rel)) return;
      var pat = rel + "/**";
      if (locExcludes.indexOf(pat) === -1) locExcludes.push(pat);
    });
    var files = fsx.walkFiles(qaRoot, {
      include: ["**/*"],
      exclude: locExcludes
    });
    var h = require("crypto").createHash("sha256");
    files.sort().forEach(function (rel) {
      h.update(rel + "\n" + fsx.sha256File(path.join(qaRoot, rel)) + "\n");
    });
    return h.digest("hex");
  }

  var running = null; /* the current child */
  var tickInFlight = false;
  var shuttingDown = false;
  var beatTimer = null;
  var intervalTimer = null;
  var lastBeatMs = 0;
  var st = loadState();

  function writeHeartbeat(tickId, deadlineMs) {
    lastBeatMs = Date.now();
    fsx.writeJsonAtomic(heartbeatFile, {
      tickId: tickId,
      pid: process.pid,
      childPid: running ? running.pid : null,
      deadlineMs: deadlineMs,
      writtenAt: new Date().toISOString()
    });
  }

  function spawnPass(tickId, label, deadlineMs, cb) {
    var child = cp.spawn(process.execPath, [path.join(qaRoot, "bin", "verify.js"), "--quiet", "--label", label], {
      stdio: ["ignore", "pipe", "pipe"],
      env: process.env,
      windowsHide: true
    });
    var out = "";
    /* Bounded capture: only the tail is ever used, and a chatty pass
       running for minutes must not accumulate unbounded output. */
    var OUT_CAP = 65536;
    child.stdout.on("data", function (d) {
      out = (out + d).slice(-OUT_CAP);
    });
    child.stderr.on("data", function (d) {
      out = (out + d).slice(-OUT_CAP);
    });
    running = child;
    child.on("exit", function (code, signal) {
      running = null;
      cb({ code: code, signal: signal, outputTail: out.split("\n").slice(-20).join("\n") });
    });
    child.on("error", function (e) {
      running = null;
      cb({ code: null, signal: null, spawnError: e.message, outputTail: "" });
    });
    /* The real deadline, never 0: an external watchdog reading the first
       beat must not see an already-expired budget. */
    writeHeartbeat(tickId, deadlineMs);
    return child;
  }

  function preSyntaxCheck() {
    var pre = cp.spawnSync(process.execPath, [
      path.join(qaRoot, "bin", "verify.js"), "--quiet", "--json", "--only", "syntax-gate",
      "--label", "daemon-precheck"
    ], { timeout: 120000, encoding: "utf8", maxBuffer: 8 * 1024 * 1024, env: process.env, windowsHide: true });
    if (pre.error) return { ok: false, reason: "pre-check spawn failed: " + pre.error.message };
    return { ok: pre.status === 0, reason: "pre-check exit " + pre.status };
  }

  function runTick(done) {
    var tickId = new Date().toISOString();
    var plan = daemonLib.planTick(cfg.intervalMs, cfg.passBudgetMs, Date.now());
    if (plan.error) {
      journal({ at: tickId, kind: "refused", reason: plan.error });
      process.stderr.write("qa daemon: " + plan.error + "\n");
      process.exit(2);
    }

    var preFp = fingerprintHarness();
    var preOk = true;
    if (st.lastFingerprint && st.lastFingerprint !== preFp) {
      var pre = preSyntaxCheck();
      preOk = pre.ok;
      var verdict = daemonLib.driftVerdict({ preSyntaxOk: preOk, beforeFp: st.lastFingerprint, afterFp: preFp });
      journal({ at: tickId, kind: "drift-precheck", verdict: verdict.action, reason: verdict.reason });
      if (!preOk) {
        st.ticks++;
        saveState(st);
        done("skip");
        return;
      }
    }

    var attempts = 0;
    var deadlineMs = plan.deadlineMs;
    var budgetKilled = false;

    function heartbeatLoop() {
      if (!running) return;
      /* Both beat due-ness and budget classification flow through the pure
         decision core (daemon-lib) — the loop is plumbing, the module is
         every decision. */
      if (daemonLib.budgetGuard(Date.now() - plan.startAtMs, plan.budgetMs) === "exceeded" && running) {
        journal({ at: new Date().toISOString(), kind: "budget-exceeded", tick: tickId });
        budgetKilled = true;
        running.kill("SIGTERM");
        setTimeout(function () {
          if (running) running.kill("SIGKILL");
        }, daemonLib.DEFAULTS.killGraceMs);
        return;
      }
      if (daemonLib.heartbeatState(Date.now(), lastBeatMs, cfg.heartbeatMs).due) {
        writeHeartbeat(tickId, deadlineMs);
      }
    }
    beatTimer = setInterval(heartbeatLoop, cfg.heartbeatMs);
    heartbeatLoop();

    function afterPass(outcome) {
      clearInterval(beatTimer);
      /* A shutdown in flight kills the child; that exit is the shutdown,
       not a crash — never journaled against the death machine. */
      if (shuttingDown) {
        done("shutdown");
        return;
      }
      var afterFp = fingerprintHarness();
      var drift = daemonLib.driftVerdict({
        preSyntaxOk: true,
        beforeFp: preFp,
        afterFp: afterFp
      });
      if (drift.action === "wait-pass") {
        journal({ at: new Date().toISOString(), kind: "wait-pass", tick: tickId, reason: drift.reason });
        st.lastFingerprint = afterFp;
        st.ticks++;
        saveState(st);
        done("wait-pass");
        return;
      }

      if (budgetKilled) {
        /* The deadline kill is a budget outcome, not a crash: the child
           was healthy but too slow. Record it; the death machine must not
           count the daemon's own kill against the child. */
        journal({
          at: new Date().toISOString(), kind: "pass-verdict", tick: tickId,
          exitCode: null, action: "record", reason: "budget exceeded — pass killed at the deadline"
        });
        st.ticks++;
        saveState(st);
        done("budget");
        return;
      }

      if (outcome.spawnError || outcome.code === null) {
        st.deathCounter = (st.deathCounter || 0) + 1;
        if (st.deathCounter >= 2) {
          var snapFile = path.join(stateDir, "death-" + fsx.nowStamp() + ".json");
          fsx.writeJsonAtomic(snapFile, {
            at: new Date().toISOString(),
            tick: tickId,
            state: st,
            childOutcome: outcome,
            deaths: st.deathCounter
          });
          journal({
            at: new Date().toISOString(), kind: "confirmed-death",
            snapshot: path.basename(snapFile), deaths: st.deathCounter
          });
          /* Death snapshots are evidence, not an archive: keep the most
             recent few (the nowStamp names sort lexicographically). */
          try {
            var snaps = fs.readdirSync(stateDir)
              .filter(function (n) { return n.indexOf("death-") === 0 && n.slice(-5) === ".json"; })
              .sort();
            for (var si = 0; si < snaps.length - 5; si++) {
              fs.rmSync(path.join(stateDir, snaps[si]), { force: true });
            }
          } catch (eSnap) {
            /* no-silent-catch: pruning older death snapshots is best-effort */
          }
          st.deathCounter = 0;
        } else {
          journal({
            at: new Date().toISOString(), kind: "child-crash",
            reason: (outcome.spawnError || "no exit verdict")
          });
        }
        st.ticks++;
        saveState(st);
        done("crash");
        return;
      }

      st.deathCounter = 0;
      var remaining = deadlineMs - Date.now();
      var decision = daemonLib.settleRetry({
        exitCode: outcome.code,
        attempts: attempts + 1,
        remainingBudgetMs: remaining
      });
      if (decision.action === "retry") {
        attempts++;
        journal({ at: new Date().toISOString(), kind: "settle-retry", tick: tickId, reason: decision.reason });
        setTimeout(function () {
          if (shuttingDown) { done("shutdown"); return; }
          spawnPass(tickId, "daemon-tick-retry", deadlineMs, afterPass);
        }, daemonLib.DEFAULTS.retry.settleMs);
        return;
      }
      journal({
        at: new Date().toISOString(),
        kind: "pass-verdict",
        tick: tickId,
        exitCode: outcome.code,
        action: decision.action,
        reason: decision.reason
      });
      st.lastFingerprint = afterFp;
      st.ticks++;
      saveState(st);
      done(decision.action === "latch-green" ? "green" : (outcome.code === 0 ? "green" : "red"));
    }

    attempts = 1;
    spawnPass(tickId, "daemon-tick", deadlineMs, afterPass);
  }

  function scheduleTick() {
    if (tickInFlight || shuttingDown) return;
    tickInFlight = true;
    runTick(function (outcomeKind) {
      tickInFlight = false;
      if (parsed.flags.json) {
        process.stdout.write(JSON.stringify({ kind: "tick", tick: st.ticks, outcome: outcomeKind }) + "\n");
      } else if (!parsed.flags.quiet) {
        process.stdout.write("qa daemon: tick " + (st.ticks) + " -> " + outcomeKind + "\n");
      }
      if (parsed.flags.once) {
        clearInterval(intervalTimer);
        process.exit(0);
      }
    });
  }

  intervalTimer = setInterval(scheduleTick, cfg.intervalMs);
  /* The first tick starts almost immediately — the interval governs the
     following ticks. */
  setTimeout(scheduleTick, 1000);

  function shutdown() {
    if (shuttingDown) return;
    shuttingDown = true;
    clearInterval(intervalTimer);
    clearInterval(beatTimer);
    if (running) {
      running.kill("SIGTERM");
      setTimeout(function () {
        if (running) running.kill("SIGKILL");
        process.exit(0);
      }, daemonLib.DEFAULTS.killGraceMs);
      return;
    }
    journal({ at: new Date().toISOString(), kind: "shutdown", ticks: st.ticks });
    process.exit(0);
  }
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);
}

main();
