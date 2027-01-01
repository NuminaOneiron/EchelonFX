"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/log-checker/plugin.js — the runtime log gate.

   A read model over recorded log files under the harness logs location
   (default: the newest matched file — during a managed run that is the
   run's own log, where genuine [ERROR] lines from earlier plugins in the
   same run are real findings, and a trailing line without a final newline
   is a torn write that is ignored). The analysis passes live in lib.js;
   the pattern families and windows are config data. Any error-severity
   finding fails the gate; the informational passes (silent failures,
   repeated warnings, stack traces) ride along in the counts.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 360).
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "log-checker",
  kind: "tool",
  version: "1.0.0",
  description: "Runtime log analysis over recorded log files: errors, silent failures, repeated warnings, state races",
  requires: [],
  provides: ["log-checker"],
  cli: {
    options: [
      { name: "include", type: "array", target: "include",
        description: "include globs (replaces the configured set)" },
      { name: "lookback", type: "value", target: "lookback", parse: "int",
        description: "how many recent log files to analyze" },
      { name: "exclude", type: "array", target: "exclude",
        description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function (ctx) {
    var cfg = ctx.config;
    fsx.assertPositiveInt(cfg.lookback, "log-checker.config.lookback");
    fsx.assertPositiveInt(cfg.repeatWindowMs, "log-checker.config.repeatWindowMs");
    fsx.assertPositiveInt(cfg.repeatThreshold, "log-checker.config.repeatThreshold");
    fsx.assertPositiveInt(cfg.stateWindowMs, "log-checker.config.stateWindowMs");
    (Array.isArray(cfg.errorLevels) ? cfg.errorLevels : []).forEach(function (l) {
      if (typeof l !== "string" || !l.trim()) {
        throw new Error("log-checker: errorLevels entries must be non-empty strings");
      }
    });
    (Array.isArray(cfg.statePatterns) ? cfg.statePatterns : []).forEach(function (sp, i) {
      if (!sp || typeof sp.re !== "string" || !sp.re) {
        throw new Error("log-checker: statePatterns[" + i + "] must carry a non-empty re string");
      }
      try {
        new RegExp(sp.re, "i");
      } catch (e) {
        throw new Error("log-checker: statePatterns[" + i + "] re is invalid: " + e.message);
      }
    });
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var compiled = lib.compileConfig(cfg);
    var logsDir = ctx.paths.locations.logs;
    var matched = fsx.walkFiles(logsDir, { include: cfg.include, exclude: cfg.exclude })
      .filter(fsx.makeMatcher(cfg.include, cfg.exclude));
    if (!matched.length) {
      return {
        status: "skip",
        summary: "no log files yet — log analysis judges recorded sessions",
        metrics: { files: 0 },
        findings: []
      };
    }
    /* Log names are lexicographically chronological: take the newest
       lookback of them and analyze newest-first. Every pass is pure
       aggregation over per-file findings, so the order shapes only the
       report's finding sequence, never a verdict. */
    matched.sort();
    var start = Math.max(0, matched.length - cfg.lookback);
    var files = matched.slice(start).reverse();
    var findings = [];
    var totals = {
      lines: 0, errors: 0, silentFailures: 0,
      repeatedWarnings: 0, inconsistentStates: 0, stackTraces: 0
    };
    files.forEach(function (name) {
      var content;
      try {
        content = fs.readFileSync(path.join(logsDir, name), "utf8");
      } catch (e) {
        findings.push({
          type: "log-analysis", checkId: "READ", severity: "error", file: name, line: 0,
          symbol: "", verdict: "unreadable",
          evidence: "log file could not be read (" + e.message + ")"
        });
        return;
      }
      var res = lib.analyzeLogText(content, compiled, name);
      findings = findings.concat(res.findings);
      totals.lines += res.stats.lines;
      totals.errors += res.stats.errors;
      totals.silentFailures += res.stats.silentFailures;
      totals.repeatedWarnings += res.stats.repeatedWarnings;
      totals.inconsistentStates += res.stats.inconsistentStates;
      totals.stackTraces += res.stats.stackTraces;
    });
    var errors = findings.filter(function (f) { return f.severity === "error"; }).length;
    var infos = findings.length - errors;
    var summary = files.length + " log file(s), " + totals.lines + " lines — " +
      errors + " error, " + infos + " info";
    if (errors) {
      var byCheck = {};
      findings.forEach(function (f) { byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1; });
      var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
      summary += ": " + parts.join(", ");
    }
    if (summary.length > 400) summary = summary.slice(0, 397) + "…";
    return {
      status: errors ? "fail" : "pass",
      summary: summary,
      metrics: {
        files: files.length,
        lines: totals.lines,
        findings: findings.length,
        errors: errors
      },
      findings: findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
