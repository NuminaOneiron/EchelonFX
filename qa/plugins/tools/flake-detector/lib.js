"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/flake-detector/lib.js — rerun-matrix flake classification.

   Classification:
     stable   — passed every observed run
     flaky    — failed SOME observed runs; flakeRate = the minority
                outcome fraction: min(passRuns, failRuns) / observed
     failing  — failed EVERY observed run ("deterministically failing";
                flakeRate 0 — NOT flaky)
   A suite missing from an iteration's results is classified over its
   OBSERVED runs only. The campaign driver is impure (spawnSync per
   iteration through the test-runner lib); the classification is pure
   and pinned by the selftest.
   ───────────────────────────────────────────────────────────────────────────── */

/* Pure: classify one suite from its observed outcomes. */
function classifyObserved(outcomes) {
  /* outcomes: array of "pass" | "fail" | "timeout" | "error" (an
     iteration's verdict for this suite); pass-ish = pass, else fail-ish. */
  var observed = outcomes.length;
  if (!observed) return { status: "missing", flakeRate: 0, observed: 0 };
  var passRuns = 0;
  var failRuns = 0;
  outcomes.forEach(function (o) {
    if (o === "pass") passRuns++;
    else failRuns++;
  });
  if (failRuns === 0) return { status: "stable", flakeRate: 0, observed: observed, passRuns: passRuns };
  if (passRuns === 0) {
    return { status: "failing", flakeRate: 0, observed: observed, failRuns: failRuns };
  }
  var minority = Math.min(passRuns, failRuns);
  return {
    status: "flaky",
    flakeRate: Math.round((minority / observed) * 1000) / 1000,
    observed: observed,
    passRuns: passRuns,
    failRuns: failRuns
  };
}

/* Pure: classify a whole campaign. campaign: array of iterations, each
   {results: [{name, status}]}. Returns {bySuite, counts}. */
function classifyCampaign(campaign) {
  var observed = {};
  campaign.forEach(function (iter) {
    (iter.results || []).forEach(function (r) {
      if (!observed[r.name]) observed[r.name] = [];
      observed[r.name].push(r.status);
    });
  });
  var bySuite = {};
  var counts = { stable: 0, flaky: 0, failing: 0, missing: 0 };
  Object.keys(observed).sort().forEach(function (name) {
    var c = classifyObserved(observed[name]);
    bySuite[name] = c;
    if (counts[c.status] !== undefined) counts[c.status]++;
  });
  return { bySuite: bySuite, counts: counts };
}

/* Pure: findings for the red classes. */
function findingsFor(classified, severity) {
  var out = [];
  Object.keys(classified.bySuite).sort().forEach(function (name) {
    var c = classified.bySuite[name];
    if (c.status === "flaky") {
      out.push({
        type: "flake", checkId: "FL1", severity: severity, file: name, line: 0,
        evidence: "flaky — failed " + c.failRuns + "/" + c.observed +
          " observed run(s), flakeRate " + c.flakeRate,
        verdict: "nondeterministic outcome"
      });
    } else if (c.status === "failing") {
      out.push({
        type: "flake", checkId: "FL2", severity: severity, file: name, line: 0,
        evidence: "deterministically failing — failed " + c.observed + "/" + c.observed +
          " observed run(s)",
        verdict: "failing every run"
      });
    }
  });
  return out;
}

/* Impure: run the campaign through the test-runner lib. */
function runCampaign(opts) {
  var runnerLib = opts.runnerLib;
  var campaign = [];
  for (var i = 0; i < opts.runs; i++) {
    var res = runnerLib.runSuites({
      suites: opts.suites,
      projectRoot: opts.projectRoot,
      engine: opts.engine
    });
    campaign.push({ results: res.results });
  }
  return campaign;
}

module.exports = {
  classifyObserved: classifyObserved,
  classifyCampaign: classifyCampaign,
  findingsFor: findingsFor,
  runCampaign: runCampaign
};
