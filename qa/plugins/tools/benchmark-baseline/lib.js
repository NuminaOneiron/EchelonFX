"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/benchmark-baseline/lib.js — wall-clock baselines as data.

   Statistics:
   - per benchmark, N timed samples (default 3), summarized by MEDIAN and
     MAD (median absolute deviation) — single-run deltas are noise-prone
     on shared hosts, so the band is variance-aware;
   - regression band: median + max(madK x MAD, minPct% of median) — the
     defaults are madK 3 and minPct 12;
   - baselines are DATA (a committed JSON map of {medianMs, madMs});
     an unbaselined benchmark is a warn finding, a regression is an
     error finding. FailOn decides which are fatal ("never" is the
     informational default).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var trLib = require("../test-runner/lib.js");

function median(xs) {
  if (!Array.isArray(xs) || xs.length === 0) return NaN;
  var s = xs.slice().sort(function (a, b) { return a - b; });
  var mid = Math.floor(s.length / 2);
  return s.length % 2 ? s[mid] : (s[mid - 1] + s[mid]) / 2;
}

function mad(xs) {
  var m = median(xs);
  if (!isFinite(m)) return NaN;
  return median(xs.map(function (x) { return Math.abs(x - m); }));
}

/* The regression band for a baseline entry. */
function bandFor(baseline, opts) {
  var madK = (opts && opts.madK) || 3;
  var minPct = (opts && opts.minPct) || 12;
  return baseline.medianMs + Math.max(
    madK * (baseline.madMs || 0),
    (minPct / 100) * baseline.medianMs
  );
}

/* Pure verdict for one benchmark's samples against its baseline entry. */
function checkOne(name, samples, baseline, opts) {
  if (!baseline) {
    return {
      name: name, verdict: "unbaselined", currentMedian: median(samples),
      band: null, samples: samples.length
    };
  }
  var cur = median(samples);
  var band = bandFor(baseline, opts);
  return {
    name: name,
    verdict: cur > band ? "regression" : "ok",
    currentMedian: cur,
    band: Math.round(band * 100) / 100,
    baselineMedian: baseline.medianMs,
    samples: samples.length
  };
}

/* Impure: one timed sample — wall-clock durationMs of a bounded spawn. */
function timeOnce(opts) {
  /* opts: {suite:{entry,args,timeoutMs,engine}, projectRoot} */
  var entry = path.resolve(opts.projectRoot, opts.suite.entry);
  if (!fsx.isFile(entry)) return { error: "entry missing: " + opts.suite.entry };
  var t0 = Date.now();
  var r;
  try {
    var engine = opts.suite.engine || process.execPath;
    var er = trLib.resolveEngineSpawn(engine);
    var args = [entry].concat(opts.suite.args || []);
    if (er.cmdMode) {
      /* Windows .cmd/.bat shim — same comspec route as test-runner.runSuite. */
      var cmdline = [er.file].concat(args).map(trLib.cmdQuoteArg).join(" ");
      r = require("child_process").spawnSync(
        process.env.comspec || "cmd.exe",
        ["/d", "/s", "/c", '"' + cmdline + '"'], {
          cwd: opts.projectRoot,
          timeout: opts.suite.timeoutMs || 60000,
          encoding: "utf8",
          maxBuffer: 8 * 1024 * 1024,
          env: process.env,
          windowsVerbatimArguments: true,
          windowsHide: true
        });
    } else {
      r = require("child_process").spawnSync(er.file, args, {
        cwd: opts.projectRoot,
        timeout: opts.suite.timeoutMs || 60000,
        encoding: "utf8",
        maxBuffer: 8 * 1024 * 1024,
        env: process.env
      });
    }
  } catch (e) {
    return { error: "spawn failed: " + e.message };
  }
  var durationMs = Date.now() - t0;
  if (r.error) return { error: r.error.message, durationMs: durationMs };
  if (r.status !== 0) return { error: "exit " + r.status, durationMs: durationMs };
  return { durationMs: durationMs };
}

/* Full scan. opts: {root, benchmarks, baselines, runsPerBenchmark, madK,
   minPct}. runsPerBenchmark < 1 is refused — zero samples yield NaN
   medians and a meaningless "ok". Returns {checks, findings}. */
function scanBenchmarks(opts) {
  var checks = [];
  var findings = [];
  var n = opts.runsPerBenchmark || 3;
  if (typeof n !== "number" || !isFinite(n) || n < 1) {
    throw new Error("benchmark-baseline: runsPerBenchmark must be a positive integer, got: " +
      JSON.stringify(opts.runsPerBenchmark));
  }
  (opts.benchmarks || []).forEach(function (b) {
    var samples = [];
    for (var i = 0; i < n; i++) {
      var t = timeOnce({ suite: b, projectRoot: opts.root });
      if (t.error) {
        findings.push({
          type: "benchmark", checkId: "BM2", severity: "error", file: b.name, line: 0,
          evidence: "sample failed: " + t.error, verdict: "unmeasurable"
        });
        return;
      }
      samples.push(t.durationMs);
    }
    var baseline = (opts.baselines || {})[b.name];
    var check = checkOne(b.name, samples, baseline, { madK: opts.madK, minPct: opts.minPct });
    checks.push(check);
    if (check.verdict === "regression") {
      findings.push({
        type: "benchmark", checkId: "BM1", severity: "error", file: b.name, line: 0,
        evidence: "median " + Math.round(check.currentMedian) + "ms over the band " +
          check.band + "ms (baseline " + baseline.medianMs + "ms, samples " + samples.length + ")",
        verdict: "regression"
      });
    } else if (check.verdict === "unbaselined") {
      findings.push({
        type: "benchmark", checkId: "BM3", severity: "warn", file: b.name, line: 0,
        evidence: "no baseline committed (measured median " +
          Math.round(check.currentMedian) + "ms) — record it as data",
        verdict: "unbaselined"
      });
    }
  });
  return { checks: checks, findings: findings };
}

module.exports = {
  median: median,
  mad: mad,
  bandFor: bandFor,
  checkOne: checkOne,
  scanBenchmarks: scanBenchmarks
};
