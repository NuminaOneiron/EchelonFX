"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/benchmark-baseline-selftest/plugin.js — the band math, pinned.

   Median/MAD statistics, the variance-aware band (madK vs minPct
   dominance), the three verdicts (ok / regression / unbaselined), and a
   live three-benchmark scan with deterministic outcomes: a comfortably
   baselined benchmark stays ok, a tight baseline flags a regression,
   and a missing baseline is a warn — never a silent green.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var benchLib = require("../../tools/benchmark-baseline/lib.js");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");

module.exports = {
  name: "benchmark-baseline-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Benchmark invariants: median+MAD bands, regression verdicts, unbaselined warns, live scan",
  requires: ["sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = benchLib;
    var slot = slotctx.openSlot(ctx, "benchmark-baseline-selftest");

    /* Statistics. */
    t.eq(lib.median([3, 1, 2]), 2, "median of odd set");
    t.eq(lib.median([4, 1, 2, 3]), 2.5, "median of even set");
    t.ok(isNaN(lib.median([])), "median of empty is NaN");
    t.eq(lib.mad([1, 1, 2, 2, 4, 6, 9]), 1, "MAD is the median absolute deviation");

    /* Band dominance: 3xMAD vs 12% of median. */
    var wide = lib.bandFor({ medianMs: 100, madMs: 30 }, { madK: 3, minPct: 12 });
    t.eq(wide, 190, "3xMAD dominates when MAD is wide (100 + 90)");
    var narrow = lib.bandFor({ medianMs: 100, madMs: 1 }, { madK: 3, minPct: 12 });
    t.eq(narrow, 112, "12% dominates when MAD is narrow (100 + 12)");
    var zero = lib.bandFor({ medianMs: 100, madMs: 0 }, { madK: 3, minPct: 12 });
    t.eq(zero, 112, "zero MAD still leaves the 12% floor");

    /* Verdicts. */
    t.eq(lib.checkOne("b", [100, 101, 99], { medianMs: 100, madMs: 1 }, { madK: 3, minPct: 12 }).verdict,
      "ok", "inside the band: ok");
    t.eq(lib.checkOne("b", [100, 101, 99], { medianMs: 50, madMs: 1 }, { madK: 3, minPct: 12 }).verdict,
      "regression", "past the band: regression");
    t.eq(lib.checkOne("b", [100], null, {}).verdict, "unbaselined", "no baseline: unbaselined");

    /* Live scan: three benchmarks with deterministic outcomes. */
    var proj = path.join(slot, "proj");
    slotctx.writeFixtures(proj, {
      "quick.js": "process.exit(0);\n"
    });
    var res = lib.scanBenchmarks({
      root: proj,
      runsPerBenchmark: 3,
      madK: 3,
      minPct: 12,
      benchmarks: [
        { name: "comfortable", entry: "quick.js", timeoutMs: 30000, engine: process.execPath },
        { name: "tight", entry: "quick.js", timeoutMs: 30000, engine: process.execPath },
        { name: "missing", entry: "quick.js", timeoutMs: 30000, engine: process.execPath }
      ],
      baselines: {
        comfortable: { medianMs: 5000, madMs: 100 },
        tight: { medianMs: 0.5, madMs: 0.01 }
      }
    });
    var verdicts = {};
    res.checks.forEach(function (c) { verdicts[c.name] = c.verdict; });
    t.eq(verdicts.comfortable, "ok", "a comfortably baselined benchmark is ok");
    t.eq(verdicts.tight, "regression", "a tight baseline flags the same wall time as a regression");
    t.eq(verdicts.missing, "unbaselined", "a missing baseline is unbaselined");

    var byCheck = {};
    res.findings.forEach(function (f) { byCheck[f.checkId] = f; });
    t.ok(byCheck.BM1 && byCheck.BM1.file === "tight" && byCheck.BM1.severity === "error",
      "the regression finding is error severity (BM1)");
    t.ok(byCheck.BM3 && byCheck.BM3.file === "missing" && byCheck.BM3.severity === "warn",
      "the unbaselined finding is warn severity (BM3)");
    t.ok(!byCheck.BM2, "no measurement failures in the fixture campaign");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
