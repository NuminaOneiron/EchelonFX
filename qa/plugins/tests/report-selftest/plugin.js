"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/report-selftest/plugin.js — the report toolchain, pinned.

   Covers the 1.10.0 report surface end to end with synthetic data:
     - diff.js: run-vs-run partition (added/removed/kept) and the spec-drift
       guard (equal digests pass, diverging digests refuse, missing digest
       warns);
     - crossdiff.js: cross-runtime signature parity — exact sets pass, a
       one-side finding is a mismatch, the mirrored qa/ tree is filtered on
       both sides, one-sided plugins are absence rather than evidence;
     - report-html.js: static rendering is entity-escaped (finding evidence
       is untrusted data) and self-contained;
     - schema.js: the emitted grammar is generated from config.js's key
       tables — a validator key the schema misses (or the reverse) fails here;
     - report.js: retention + the index.json rebuild stay consistent after
       writes and prunes.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var tassert = require("../_helpers/tassert.js");
var diffLib = require("../../../core/diff.js");
var crossLib = require("../../../core/crossdiff.js");
var htmlLib = require("../../../core/report-html.js");
var schemaLib = require("../../../core/schema.js");
var reportLib = require("../../../core/report.js");
var configLib = require("../../../core/config.js");

function fakeReport(runId, digest, entries) {
  return {
    harness: { name: "t", version: "0", runId: runId, label: null,
      specDigest: digest === undefined ? undefined : digest },
    sequence: entries.map(function (e) { return e.name; }),
    plugins: entries,
    aggregate: { status: "pass", counts: { pass: entries.length, fail: 0, skip: 0, error: 0 } }
  };
}

function entry(name, findings, truncated) {
  var e = { name: name, status: "pass", summary: "s", findings: findings };
  if (truncated) e.findingsTruncated = true;
  return e;
}

function finding(type, checkId, file, line) {
  return { type: type, checkId: checkId, severity: "warn", file: file,
    line: line, evidence: "e", verdict: "v" };
}

module.exports = {
  name: "report-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Diff guard, cross-runtime parity, HTML export, schema grammar, index retention",
  requires: ["sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();

    /* ── diff.js: the run-vs-run partition ── */
    var a = fakeReport("r1", "digest-1", [
      entry("lint-gate", [finding("lint", "L1", "src/a.js", 3), finding("lint", "L2", "src/b.js", 7)])
    ]);
    var b = fakeReport("r2", "digest-1", [
      entry("lint-gate", [finding("lint", "L2", "src/b.js", 7), finding("lint", "L3", "src/c.js", 1)])
    ]);
    var d = diffLib.diffReports(a, b);
    t.eq(d.counts, { added: 1, removed: 1, kept: 1 }, "run diff partitions added/removed/kept");
    t.eq(d.added[0].finding.checkId, "L3", "the added finding is the B-only one");

    /* ── diff.js: the spec-drift guard ── */
    t.eq(diffLib.specGuard(a, b).ok, true, "equal digests pass the guard");
    var drifted = fakeReport("r3", "digest-2", []);
    var g1 = diffLib.specGuard(a, drifted);
    t.ok(!g1.ok, "diverging digests are refused");
    t.ok(g1.reason.indexOf("--allow-spec-drift") !== -1, "the refusal names the override flag");
    var g2 = diffLib.specGuard(fakeReport("r4", undefined, []), b);
    t.ok(g2.ok && g2.warn, "a missing digest warns but does not refuse");

    /* ── crossdiff.js: cross-runtime signature parity ── */
    var nodeSide = fakeReport("n1", "digest-1", [
      entry("lint-gate", [finding("lint", "L1", "src/a.js", 3),
        finding("lint", "L9", "qa/core/node-only.js", 2)]),
      entry("core-selftest", [finding("test", "T1", "src/x.js", 1)])
    ]);
    var csSide = fakeReport("c1", "digest-1", [
      entry("lint-gate", [finding("lint", "L1", "src/a.js", 3)]),
      entry("parser-regression", [finding("test", "P1", "src/y.js", 1)])
    ]);
    var x1 = crossLib.crossDiffReports(nodeSide, csSide);
    t.eq(x1.exact, true, "identical project signatures are exact parity");
    t.eq(x1.counts.aSignatures, 1, "the mirrored qa/ tree is filtered on the A side");
    t.eq(x1.skippedPlugins.a.join(","), "core-selftest", "A-only plugins are skipped, not mismatches");
    t.eq(x1.skippedPlugins.b.join(","), "parser-regression", "B-only plugins are skipped, not mismatches");

    var csSide2 = fakeReport("c2", "digest-1", [
      entry("lint-gate", [finding("lint", "L1", "src/a.js", 3),
        finding("lint", "L5", "src/d.js", 9)])
    ]);
    var x2 = crossLib.crossDiffReports(nodeSide, csSide2);
    t.eq(x2.exact, false, "a one-side project signature is a parity mismatch");
    t.eq(x2.counts.bOnly, 1, "the mismatch is attributed to the B side");
    t.eq(x2.bOnly[0].finding.checkId, "L5", "the mismatch carries the finding for display");
    var x3 = crossLib.crossDiffReports(nodeSide, csSide2, { projectOnly: false });
    t.ok(x3.counts.aSignatures > x2.counts.aSignatures,
      "projectOnly:false includes the mirrored qa/ tree on both sides");

    /* Run-report artifact anchors are parity noise: a timing/trend finding
       points at THIS runtime's run history (host-dependent durations, pass
       counts), so two runtimes can never match on a bare run-N.json anchor. */
    var timingA = fakeReport("n2", "digest-1", [
      entry("suite-timing", [finding("suite-timing", "ST1", "run-1.json", 0),
        finding("suite-timing", "ST1", "src/run-1.json", 0)])
    ]);
    var timingB = fakeReport("c3", "digest-1", [
      entry("suite-timing", [finding("suite-timing", "ST1", "run-2.json", 0),
        finding("suite-timing", "ST1", "src/run-1.json", 0)])
    ]);
    var x4 = crossLib.crossDiffReports(timingA, timingB);
    t.eq(x4.exact, true,
      "bare run-N.json anchors are dropped on both sides, never a mismatch");
    t.eq(x4.counts.aSignatures, 1,
      "a project file under a run-like name (src/run-1.json) still counts");
    t.eq(x4.counts.bSignatures, 1,
      "the B side's project anchor survives; its bare anchor is dropped");
    var histA = fakeReport("n3", "digest-1", [
      entry("suite-timing", [finding("suite-timing", "ST1", "run-1.json", 0)])
    ]);
    var histB = fakeReport("c4", "digest-1", [entry("suite-timing", [])]);
    var x5 = crossLib.crossDiffReports(histA, histB);
    t.eq(x5.exact, true,
      "one runtime has run history, the other none — still exact parity");

    /* ── report-html.js: escaped, self-contained rendering ── */
    var evil = fakeReport("r5", "digest-1", [
      entry("lint-gate", [{ type: "x", checkId: "E1", severity: "error", file: "a.js",
        line: 1, evidence: "<script>alert(1)</script>", verdict: "&" }])
    ]);
    var html = htmlLib.renderRunReportHtml(evil);
    t.ok(html.indexOf("<script>alert(1)</script>") === -1,
      "finding evidence never lands in the page unescaped");
    t.ok(html.indexOf("&lt;script&gt;") !== -1, "evidence is entity-escaped");
    t.ok(html.indexOf("r5") !== -1, "the run id is rendered");
    t.ok(html.indexOf("PASS") !== -1, "the aggregate verdict is rendered");
    t.ok(html.indexOf("</style>") !== -1 && html.indexOf("</html>") !== -1,
      "the page is well-formed and self-contained");

    /* ── schema.js: generated from the validator's key tables ── */
    var schema = schemaLib.buildMasterSchema();
    var parsed = JSON.parse(JSON.stringify(schema));
    t.ok(parsed, "the schema is JSON-round-trippable");
    t.eq(Object.keys(schema.properties).sort(), configLib.MASTER_KEYS.slice().sort(),
      "schema top-level keys equal MASTER_KEYS exactly");
    t.eq(Object.keys(schema.properties.harness.properties).sort(),
      configLib.HARNESS_KEYS.slice().sort(), "harness keys equal HARNESS_KEYS exactly");
    t.eq(Object.keys(schema.properties.locations.properties).sort(),
      configLib.LOCATION_KEYS.slice().sort(), "location keys equal LOCATION_KEYS exactly");
    t.ok(schema.properties.tools.additionalProperties &&
      typeof schema.properties.tools.additionalProperties === "object",
      "tool sections share the strict per-plugin grammar");

    /* ── report.js: retention + index.json consistency ── */
    var slot = ctx.services.sandbox.allocate({
      baseDir: ctx.paths.locations.sandbox, runId: ctx.harness.runId, id: "report-selftest"
    });
    var reportsDir = path.join(slot, "reports");
    var st1 = { data: { counters: { runSeq: 1 } } };
    var st2 = { data: { counters: { runSeq: 2 } } };
    reportLib.writeRunReport(reportsDir, fakeReport("run-1", "d", []), 0, st1);
    reportLib.writeRunReport(reportsDir, fakeReport("run-2", "d", []), 0, st2);
    var idx = JSON.parse(fs.readFileSync(path.join(reportsDir, "index.json"), "utf8"));
    t.eq(idx.runs.length, 2, "the index lists every run report");
    t.eq(idx.runs[0].runId, "run-2", "the index is newest-first");
    var st3 = { data: { counters: { runSeq: 3 } } };
    var wr = reportLib.writeRunReport(reportsDir, fakeReport("run-3", "d", []), 1, st3);
    var idx2 = JSON.parse(fs.readFileSync(path.join(reportsDir, "index.json"), "utf8"));
    t.eq(idx2.runs.length, 1, "retention pruned the index with the reports");
    t.eq(idx2.runs[0].runId, "run-3", "the survivor is the newest run");
    t.ok(fs.existsSync(wr.file), "the written report file exists");
    t.ok(!fs.existsSync(path.join(reportsDir, "run-1.json")), "retention removed the oldest");

    ctx.services.sandbox.release({ sandboxDir: slot });
    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
