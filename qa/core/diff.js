"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/diff.js — findings diff between two run reports.

   Every gate's persisted findings share the repo-wide shape
   {type, checkId, severity, file, line?, symbol?, evidence, verdict}; the
   identity of a finding across runs is (plugin, type, checkId, file, line) —
   evidence and verdict prose describe content that may itself have changed,
   so they never participate in the key.

   Reports only carry CAPPED findings (reportEntry caps at 500 and flags
   findingsTruncated), so a diff is exact only below the cap; a truncated
   side is noted by the CLI rather than silently compared.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");

/* "plugin\u0000type\u0000checkId\u0000file\u0000line" — NUL-joined so no
   field value can forge a boundary. */
function findingKey(plugin, f) {
  return [plugin, f.type || "", f.checkId || f.rule || "", f.file || "",
    String(f.line || 0)].join("\u0000");
}

/* Flatten one report's plugin entries into {key -> {plugin, finding}}. */
function collect(report) {
  var map = {};
  var entries = report && Array.isArray(report.plugins) ? report.plugins : [];
  entries.forEach(function (e) {
    var fs = e && Array.isArray(e.findings) ? e.findings : [];
    fs.forEach(function (f) {
      if (!f || typeof f !== "object") return;
      map[findingKey((e && e.name) || "?", f)] = { plugin: (e && e.name) || "?", finding: f };
    });
  });
  return map;
}

function byLocation(x, y) {
  var a = x.finding || {}, b = y.finding || {};
  var keys = ["plugin", "file", "line", "checkId"];
  for (var i = 0; i < keys.length; i++) {
    var k = keys[i];
    var av = String(a[k] === undefined ? (x.plugin || "") : a[k]);
    var bv = String(b[k] === undefined ? (y.plugin || "") : b[k]);
    var an = Number(av), bn = Number(bv);
    if (!isNaN(an) && !isNaN(bn) && av !== "" && bv !== "") {
      if (an !== bn) return an - bn;
    } else if (av !== bv) {
      return av < bv ? -1 : 1;
    }
  }
  return 0;
}

/* The diff: added = in B only (regressions), removed = in A only (resolved),
   kept = present in both. Counts aggregate the same partition. */
function diffReports(reportA, reportB) {
  var am = collect(reportA);
  var bm = collect(reportB);
  var added = [], removed = [], kept = 0;
  Object.keys(bm).forEach(function (k) {
    if (am[k]) kept++; else added.push(bm[k]);
  });
  Object.keys(am).forEach(function (k) {
    if (!bm[k]) removed.push(am[k]);
  });
  added.sort(byLocation);
  removed.sort(byLocation);
  return {
    added: added,
    removed: removed,
    kept: kept,
    counts: {
      added: added.length,
      removed: removed.length,
      kept: kept
    }
  };
}

/* Accept "run-3.json", "run-3", "3", or any path ending in .json. Ids
   resolve inside the run-reports directory the caller supplies. Joined
   with path.join (not string concat): on Windows locations.state is a
   backslash path and a "/"-built result would be a mixed-separator
   spelling of the same file — fs tolerates it, display and dedup do not. */
function resolveReportPath(arg, reportsDir) {
  var s = String(arg == null ? "" : arg).trim();
  if (!s) return { ok: false, error: "empty report reference" };
  if (/\.json$/i.test(s)) {
    return { ok: true, path: s, display: s };
  }
  var m = /^(?:run-)?(\d+)$/i.exec(s);
  if (m) {
    var p = path.join(reportsDir, "run-" + m[1] + ".json");
    return { ok: true, path: p, display: "run-" + m[1] };
  }
  return { ok: false, error: 'report reference "' + s + '" is neither a .json path nor a run id' };
}

/* Spec-drift guard: two reports may only be diffed meaningfully while the
   finding grammar they were produced under is the same. The digest is
   computed at run time over qa/spec/ (specDigestOf), so equal digests mean
   equal contract files. Diverging digests are a refusal (exit 2 territory),
   a missing digest (pre-digest report) is a loud warning — the comparison
   may still be useful, it just cannot exclude spec drift. */
function specGuard(reportA, reportB) {
  var a = reportA && reportA.harness && reportA.harness.specDigest;
  var b = reportB && reportB.harness && reportB.harness.specDigest;
  if (a && b && a !== b) {
    return { ok: false, reason: "reports were produced under different spec digests (" +
      String(a).slice(0, 12) + "… vs " + String(b).slice(0, 12) + "…) — finding " +
      "identity is not guaranteed across spec versions; pass --allow-spec-drift to compare anyway" };
  }
  if (!a || !b) {
    return { ok: true, warn: "report " + (!a ? "A" : "B") + " carries no harness.specDigest " +
      "(pre-digest report) — spec drift cannot be excluded" };
  }
  return { ok: true };
}

/* Truncation flags per side, so the CLI can annotate the verdict. */
function truncationFlags(report) {
  var flags = { truncated: false, plugins: [] };
  var entries = report && Array.isArray(report.plugins) ? report.plugins : [];
  entries.forEach(function (e) {
    if (e && e.findingsTruncated) {
      flags.truncated = true;
      flags.plugins.push(e.name || "?");
    }
  });
  return flags;
}

/* findingKey is exported for crossdiff.js (same identity grammar, so a
   cross-runtime signature set is built from the one canonical key builder);
   collect stays module-internal — diffReports consumes it, an unused export
   would be a dead-code finding, not an API invitation. */
module.exports = {
  diffReports: diffReports,
  resolveReportPath: resolveReportPath,
  truncationFlags: truncationFlags,
  specGuard: specGuard,
  findingKey: findingKey
};
