"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/lint-gate/plugin.js — the lint gate plugin.

   AST-based static analysis; rules are DATA (empty by default — the
   vocabulary is project governance, the engine is the harness's). With
   zero rules the gate still parses every file under its own engine and
   reports parse errors — a soft cross-check against syntax-gate.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 330).
   ───────────────────────────────────────────────────────────────────────────── */

var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "lint-gate",
  kind: "tool",
  version: "1.1.0",
  description: "AST lint engine on vendored acorn; rules as data, empty by default",
  requires: [],
  provides: ["lint-gate"],
  cli: {
    options: [
      { name: "include", type: "array", target: "include", description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude", description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function (ctx) {
    if (ctx.config.failOn !== undefined) {
      fsx.assertOneOf(ctx.config.failOn, ["error", "warn", "never"], "lint-gate.config.failOn");
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var rules = lib.normalizeRules(cfg.rules);
    var globals = lib.normalizeGlobals(cfg.globals);
    var fatalSev = cfg.failOn || "error";
    var scan = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      rules: rules,
      globals: globals
    });

    var fatal = scan.findings.filter(function (f) {
      return f.severity === "error" || (fatalSev === "warn" && f.severity === "warn");
    });
    var ruleCount = Object.keys(rules).length;
    var zero = ruleCount === 0 ? " (0 rules configured — parse-only)" : "";

    if (fatal.length === 0 && scan.findings.length === 0) {
      return {
        status: "pass",
        summary: scan.files + " files clean under " + ruleCount + " rule(s)" + zero,
        metrics: { files: scan.files, rules: ruleCount, findings: 0 },
        findings: scan.findings
      };
    }
    if (fatal.length === 0) {
      return {
        status: "pass",
        summary: scan.files + " files; " + scan.findings.length +
          " warn-severity finding(s) reported (failOn: " + fatalSev + ")" + zero,
        metrics: { files: scan.files, rules: ruleCount, warns: scan.findings.length },
        findings: scan.findings
      };
    }
    var byRule = {};
    scan.findings.forEach(function (f) { byRule[f.checkId] = (byRule[f.checkId] || 0) + 1; });
    var parts = Object.keys(byRule).sort().map(function (r) { return r + " x" + byRule[r]; });
    return {
      status: "fail",
      summary: fatal.length + " fatal lint finding(s) in " + scan.files + " files: " +
        parts.join(", ") + zero,
      metrics: { files: scan.files, rules: ruleCount, findings: scan.findings.length, fatal: fatal.length },
      findings: scan.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
