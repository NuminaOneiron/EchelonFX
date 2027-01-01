"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/header-lint/plugin.js — the header-lint gate.

   Every scanned file carries a standardized block-comment header: its own
   path, a purpose description, and none of the marker debris a rotting
   header collects. This is a universal plugin: file selection is
   include/exclude globs, the prefix lines allowed ahead of a header, the
   forbidden markers, the minimum description length, and every check's
   severity are all configuration data. Config is validated loudly at
   init — a typo can never silently disable a check.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 320).
   ───────────────────────────────────────────────────────────────────────────── */

var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

var KNOWN_CHECKS = ["HL1", "HL2", "HL3", "HL4", "HL5", "HL6"];
var KNOWN_SEVERITIES = ["error", "warn", "info"];

/* Data-shaped severities (the encoding-gate precedent): unknown check ids
   and off-vocabulary values refuse loudly at the boundary. */
function resolveSeverities(raw) {
  var resolved = {
    HL1: "error", HL2: "error", HL3: "error",
    HL4: "error", HL5: "error", HL6: "error"
  };
  var given = raw || {};
  for (var key in given) {
    if (!Object.prototype.hasOwnProperty.call(given, key)) continue;
    if (KNOWN_CHECKS.indexOf(key) === -1) {
      throw new Error("header-lint: severity key not one of " +
        KNOWN_CHECKS.join(", ") + ": " + JSON.stringify(key));
    }
    resolved[key] = fsx.assertOneOf(given[key], KNOWN_SEVERITIES,
      "header-lint.config.severities." + key);
  }
  return resolved;
}

module.exports = {
  name: "header-lint",
  kind: "tool",
  version: "1.0.0",
  description: "Standardized block-comment headers: path mention, purpose description, no marker debris",
  requires: [],
  provides: ["header-lint"],
  cli: {
    options: [
      { name: "include", type: "array", target: "include", description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude", description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function (ctx) {
    var conf = ctx.config;
    fsx.assertPositiveInt(conf.minContentLen, "header-lint.config.minContentLen");
    resolveSeverities(conf.severities);
    return { service: lib };
  },

  run: function (ctx) {
    var conf = ctx.config;
    var out = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: conf.include,
      exclude: conf.exclude,
      allowedPrefixes: conf.allowedPrefixes,
      forbiddenMarkers: conf.forbiddenMarkers,
      minContentLen: conf.minContentLen,
      severities: resolveSeverities(conf.severities)
    });
    if (out.findings.length === 0) {
      return {
        status: "pass",
        summary: out.files + " files — standardized headers",
        metrics: { files: out.files, findings: 0 },
        findings: out.findings
      };
    }
    var byCheck = {};
    out.findings.forEach(function (f) { byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1; });
    var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
    return {
      status: "fail",
      summary: out.findings.length + " header violation(s) in " + out.files + " files: " +
        parts.join(", "),
      metrics: { files: out.files, findings: out.findings.length },
      findings: out.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
