"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/event-contract-checker/plugin.js — the event drift gate.

   Catches drift between the two sides of an event bus before it becomes a
   silent dead listener: emits nobody subscribes to, listeners nothing
   emits to, and contract entries nothing uses. The event API shapes and
   the platform-event exemption list are config data.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 350).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "event-contract-checker",
  kind: "tool",
  version: "1.0.0",
  description: "Event drift: dead contract entries (EC1), dead emits (EC2), dead listeners (EC3); API shapes as data",
  requires: [],
  provides: ["event-contract-checker"],
  cli: {
    options: [
      { name: "contract", type: "value", target: "contractFile",
        description: "contract JSON file declaring the canonical event universe" },
      { name: "include", type: "array", target: "include",
        description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude",
        description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function () {
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var scan = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      contractFile: cfg.contractFile || null,
      emitPatterns: cfg.emitPatterns,
      subscribePatterns: cfg.subscribePatterns,
      platformEvents: cfg.platformEvents,
      payloadContractFile: cfg.payloadContractFile || null,
      payloadGlobs: cfg.payloadGlobs
    });
    var errors = scan.findings.filter(function (f) { return f.severity === "error"; });
    var names = Object.keys(scan.events).length;
    if (errors.length === 0) {
      var warns = scan.findings.length;
      return {
        status: "pass",
        summary: names + " event name(s) across " + scan.files + " files in balance" +
          (warns ? " (" + warns + " warn-severity)" : "") +
          (cfg.contractFile ? " (contract: " + cfg.contractFile + ")" : "") +
          (scan.payloadFiles ? "; " + scan.payloadFiles + " payload file(s) validated" : ""),
        metrics: { files: scan.files, events: names, warns: warns,
          payloadFiles: scan.payloadFiles },
        findings: scan.findings
      };
    }
    var byCheck = {};
    scan.findings.forEach(function (f) { byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1; });
    var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
    return {
      status: "fail",
      summary: errors.length + " dead contract entrie(s) in " + scan.files + " files: " +
        parts.join(", "),
      metrics: { files: scan.files, events: names, findings: scan.findings.length, errors: errors.length },
      findings: scan.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
