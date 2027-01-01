"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/flake-detector-selftest/plugin.js — classification, pinned.

   The classification math is pure and pinned here — structural
   self-tests, no suite runs. A campaign is a
   rerun matrix; a suite missing from an iteration is classified over
   its OBSERVED runs only; the minority-fraction flake rate is exact;
   deterministically failing is a separate class, never flaky.
   ───────────────────────────────────────────────────────────────────────────── */

var tassert = require("../_helpers/tassert.js");
var flakeLib = require("../../tools/flake-detector/lib.js");

module.exports = {
  name: "flake-detector-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Flake classification invariants: stable vs flaky (minority fraction) vs failing, partial observation",
  requires: [],
  provides: [],

  init: function () { return {}; },

  run: function () {
    var t = tassert.start();
    var lib = flakeLib;

    t.eq(lib.classifyObserved([]).status, "missing", "zero observations: missing");
    t.eq(lib.classifyObserved(["pass"]).status, "stable", "one green run: stable");
    t.eq(lib.classifyObserved(["pass", "pass", "pass"]).status, "stable", "all green: stable");
    t.eq(lib.classifyObserved(["fail"]).status, "failing", "one red run: failing (not flaky)");
    t.eq(lib.classifyObserved(["fail", "fail"]).status, "failing", "all red: failing");
    t.eq(lib.classifyObserved(["timeout"]).status, "failing", "a timeout counts as fail-ish");

    var flaky = lib.classifyObserved(["pass", "fail"]);
    t.eq(flaky.status, "flaky", "mixed outcomes: flaky");
    t.eq(flaky.flakeRate, 0.5, "1-in-2 flake rate is exact");
    var flaky2 = lib.classifyObserved(["pass", "pass", "pass", "fail", "fail"]);
    t.eq(flaky2.flakeRate, 0.4, "2-in-5 flake rate is exact");
    var timeout = lib.classifyObserved(["pass", "pass", "timeout", "error", "pass"]);
    t.eq(timeout.status, "flaky", "timeouts and errors count as fail-ish");
    t.eq(timeout.flakeRate, 0.4, "2-of-5 observed as fail-ish: rate 0.4");

    var campaign = [
      { results: [
        { name: "always-green", status: "pass" },
        { name: "sometimes", status: "pass" },
        { name: "always-red", status: "fail" }
      ] },
      { results: [
        { name: "always-green", status: "pass" },
        { name: "sometimes", status: "fail" },
        { name: "always-red", status: "fail" }
      ] },
      { results: [
        { name: "always-green", status: "pass" },
        { name: "always-red", status: "fail" }
      ] }
    ];
    var classified = lib.classifyCampaign(campaign);
    t.eq(classified.bySuite["always-green"].status, "stable", "campaign: always-green stable");
    t.eq(classified.bySuite["sometimes"].status, "flaky", "campaign: sometimes flaky");
    t.ok(classified.bySuite["sometimes"].observed === 2,
      "a suite missing from iteration 3 is classified over its 2 observed runs");
    t.eq(classified.bySuite["always-red"].status, "failing", "campaign: always-red failing");
    t.eq(classified.counts, { stable: 1, flaky: 1, failing: 1, missing: 0 }, "counts aggregate");

    var findings = lib.findingsFor(classified, "error");
    t.eq(findings.length, 2, "one finding per flaky suite and per failing suite");
    t.eq(findings.filter(function (f) { return f.checkId === "FL1"; }).length, 1,
      "the flaky suite classifies as FL1");
    t.eq(findings.filter(function (f) { return f.checkId === "FL2"; }).length, 1,
      "the failing suite classifies as FL2");
    var fl1 = findings.filter(function (f) { return f.checkId === "FL1"; })[0];
    t.ok(fl1 && /flakeRate/.test(fl1.evidence), "the flaky finding carries the rate");
    t.ok(fl1 && /\d+\/\d+ observed/.test(fl1.evidence),
      "the flaky evidence states its observed runs");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
