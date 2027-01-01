"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/crossdiff.js — findings parity between two RUNTIME reports.

   Where diff.js answers "what changed between two runs", this module answers
   "do two runtimes looking at the same tree report the same evidence". The
   signature grammar is the shared one from diff.js (findingKey: plugin, type,
   checkId, file, line — evidence prose excluded), so a signature mismatch is
   a real cross-runtime divergence, never a formatting artifact.

   Comparability rules, in order:
     - shared plugins only: a plugin present in one report but not the other
       (a runtime's own self-test family, a disabled tool) is reported as
       skipped, never as a mismatch — absence is not evidence.
     - the mirrored qa/ tree: each runtime scans its own installed qa/
       sources, which the other runtime mirrors with ITS sources. Findings
       whose file lives under qa/ are dropped on BOTH sides (projectOnly,
       on by default) — they describe different bytes by construction.
     - run-report artifacts: a finding anchored to a bare run report name
       (suite-timing ST1, test-stats TS2/TS3 — file "run-N.json") describes
       THIS runtime's run history: durations and pass counts vary by host,
       cache, and lookback, so two runtimes can never match on them. They
       are parity noise, not evidence — dropped on both sides, always.
     - truncation is inherited: a capped side flags the comparison the same
       way diff.js does.
   ───────────────────────────────────────────────────────────────────────────── */

var diffLib = require("./diff.js");

/* A bare report-file anchor (no path separators): the signature
   suite-timing/test-stats emit when a finding points at run history.
   A project file that merely LIVES under a run-like name (src/run-1.json)
   never matches — the pattern requires the bare name. */
var REPORT_ARTIFACT_RE = /^run-\d+\.json$/;

/* One report -> {plugin -> {key -> finding}} for project files only. */
function collectByPlugin(report, projectOnly) {
  var out = {};
  var entries = report && Array.isArray(report.plugins) ? report.plugins : [];
  entries.forEach(function (e) {
    if (!e || !e.name) return;
    var fs = Array.isArray(e.findings) ? e.findings : [];
    var map = {};
    fs.forEach(function (f) {
      if (!f || typeof f !== "object") return;
      var file = String(f.file || "");
      if (REPORT_ARTIFACT_RE.test(file)) return;
      if (projectOnly && (file === "qa/" || file.indexOf("qa/") === 0 ||
          file.indexOf("qa\\") === 0)) return;
      map[diffLib.findingKey(e.name, f)] = f;
    });
    out[e.name] = map;
  });
  return out;
}

function sortedKeys(map) {
  return Object.keys(map).sort();
}

/* The parity verdict. reportA and reportB are runtime reports over the same
   tree; opts.projectOnly (default true) applies the mirrored-qa/ filter. */
function crossDiffReports(reportA, reportB, opts) {
  var projectOnly = !(opts && opts.projectOnly === false);
  var aBy = collectByPlugin(reportA, projectOnly);
  var bBy = collectByPlugin(reportB, projectOnly);

  var shared = Object.keys(aBy).filter(function (n) {
    return Object.prototype.hasOwnProperty.call(bBy, n);
  }).sort();
  var skippedA = Object.keys(aBy).filter(function (n) {
    return shared.indexOf(n) === -1;
  }).sort();
  var skippedB = Object.keys(bBy).filter(function (n) {
    return shared.indexOf(n) === -1;
  }).sort();

  var perPlugin = {};
  var aOnlyAll = [], bOnlyAll = [];
  var aTotal = 0, bTotal = 0;
  shared.forEach(function (name) {
    var am = aBy[name], bm = bBy[name];
    var aOnly = sortedKeys(am).filter(function (k) { return !bm[k]; });
    var bOnly = sortedKeys(bm).filter(function (k) { return !am[k]; });
    aOnlyAll = aOnlyAll.concat(aOnly.map(function (k) { return { plugin: name, key: k, finding: am[k] }; }));
    bOnlyAll = bOnlyAll.concat(bOnly.map(function (k) { return { plugin: name, key: k, finding: bm[k] }; }));
    aTotal += sortedKeys(am).length;
    bTotal += sortedKeys(bm).length;
    perPlugin[name] = {
      a: sortedKeys(am).length,
      b: sortedKeys(bm).length,
      aOnly: aOnly.length,
      bOnly: bOnly.length,
      exact: aOnly.length === 0 && bOnly.length === 0
    };
  });

  return {
    sharedPlugins: shared,
    skippedPlugins: { a: skippedA, b: skippedB },
    perPlugin: perPlugin,
    aOnly: aOnlyAll,
    bOnly: bOnlyAll,
    exact: aOnlyAll.length === 0 && bOnlyAll.length === 0,
    counts: {
      sharedPlugins: shared.length,
      aSignatures: aTotal,
      bSignatures: bTotal,
      aOnly: aOnlyAll.length,
      bOnly: bOnlyAll.length
    },
    projectOnly: projectOnly
  };
}

module.exports = {
  crossDiffReports: crossDiffReports
};
