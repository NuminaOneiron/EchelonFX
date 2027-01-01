"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/encoding-gate/plugin.js — the encoding gate plugin.

   Byte-level file hygiene: valid UTF-8, no BOM, LF-only. The cheapest of
   all gates — a BOM or CRLF defect poisons every downstream tool's output
   determinism, so this gate earns its keep even on trees that never see
   CJK bytes. Severity of every check is data (E1/E2 error, E3/E4 warn,
   E6 off by default — the CJK policy is project governance, opt-in).

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 281).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

/* Map the data-shaped severities from config onto the lib's table,
   rejecting unknown keys loudly (a typo cannot silently disable a check). */
var KNOWN_CHECKS = ["E1", "E2", "E3", "E4", "E6", "E7", "E8", "E9"];
var KNOWN_SEVERITIES = ["error", "warn", "off"];

function resolveSeverities(raw) {
  var out = {
    E1: "error",
    E2: "error",
    E3: "warn",
    E4: "warn",
    E6: "off",
    E7: "warn",
    E8: "error",
    E9: "error"
  };
  var src = raw || {};
  Object.keys(src).forEach(function (k) {
    if (KNOWN_CHECKS.indexOf(k) === -1) {
      throw new Error("encoding-gate: unknown severity key " + JSON.stringify(k) +
        " (allowed: " + KNOWN_CHECKS.join(", ") + ")");
    }
    if (KNOWN_SEVERITIES.indexOf(src[k]) === -1) {
      throw new Error("encoding-gate: severity for " + k + " must be error|warn|off, got " +
        JSON.stringify(src[k]));
    }
    out[k] = src[k];
  });
  return out;
}

/* The structured-format extension map: dot-prefixed lowercase extensions
   per format, validated loudly. Sniffed extensions decide by content. */
var STRUCTURED_KEYS = ["json", "jsonl", "xml", "sniff"];

function resolveStructured(raw) {
  var out = { json: [".json"], jsonl: [".jsonl"], xml: [".xml"], sniff: [".fixture"] };
  var src = raw || {};
  Object.keys(src).forEach(function (k) {
    if (STRUCTURED_KEYS.indexOf(k) === -1) {
      throw new Error("encoding-gate: unknown structured key " + JSON.stringify(k) +
        " (allowed: " + STRUCTURED_KEYS.join(", ") + ")");
    }
    if (!Array.isArray(src[k]) || src[k].some(function (x) { return typeof x !== "string" ||
        !/^\.[a-z0-9]+$/.test(x); })) {
      throw new Error("encoding-gate: structured." + k + " must be an array of dot-prefixed " +
        "lowercase extensions (e.g. \".json\")");
    }
    out[k] = src[k].slice();
  });
  return out;
}

module.exports = {
  name: "encoding-gate",
  kind: "tool",
  version: "1.1.0",
  description: "Byte-level encoding gate: UTF-8, BOM policy, line endings, JSON/XML syntax; severities as data",
  requires: [],
  provides: ["encoding-gate"],
  cli: {
    options: [
      { name: "strict", type: "flag", target: "strict", description: "warn-severity findings become fatal" },
      { name: "include", type: "array", target: "include", description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude", description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function () {
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var severities = resolveSeverities(cfg.severities);
    var structured = resolveStructured(cfg.structured);
    var strict = !!cfg.strict;
    var scan = lib.scanFiles({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      severities: severities,
      structured: structured
    });
    var fatal = scan.findings.filter(function (f) {
      return f.severity === "error" || (strict && f.severity === "warn");
    });
    if (fatal.length === 0) {
      var note = scan.findings.length
        ? "; " + scan.findings.length + " warn-severity finding(s) reported (strict: off)"
        : "";
      return {
        status: "pass",
        summary: scan.files + " files byte-clean (UTF-8, no BOM, LF-only)" + note,
        metrics: { files: scan.files, warns: scan.findings.length },
        findings: scan.findings
      };
    }
    var byCheck = {};
    scan.findings.forEach(function (f) { byCheck[f.checkId] = (byCheck[f.checkId] || 0) + 1; });
    var parts = Object.keys(byCheck).sort().map(function (c) { return c + " x" + byCheck[c]; });
    return {
      status: "fail",
      summary: fatal.length + " fatal encoding finding(s) in " + scan.files + " files: " +
        parts.join(", "),
      metrics: { files: scan.files, findings: scan.findings.length, fatal: fatal.length },
      findings: scan.findings
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
