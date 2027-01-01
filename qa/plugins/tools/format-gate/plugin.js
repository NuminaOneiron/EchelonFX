"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/format-gate/plugin.js — the format gate plugin.

   Check mode (default): scan the matched files, report findings, fail on
   any violation. Fix mode (config fixMode "check-and-fix", or the harness
   --fix flag): every file about to be rewritten is first guarded through
   the backup service (byte-verified copy), then fixed, then the whole set
   is re-scanned — what stands after the run is what was verified.

   Findings use the repo-wide finding shape; checkIds are the rule names —
   trailingWhitespace, finalNewline, tabIndentation, maxLineLength,
   doubleBlankLines — plus READ for unreadable files (an unreadable file
   must never read as "clean").

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 300).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "format-gate",
  kind: "tool",
  version: "1.1.0",
  description: "Deterministic whitespace/format gate with a content-addressed verdict cache and guarded fix mode",
  requires: ["backup"],
  provides: ["format-gate"],
  cli: {
    options: [
      { name: "include", type: "array", target: "include", description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude", description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function (ctx) {
    fsx.ensureDir(ctx.paths.pluginState);
    var cfg = ctx.config;
    /* Config values are validated loudly at the boundary — a typo must
       never silently disable a rule or switch the gate into fix mode. */
    fsx.assertOneOf(cfg.fixMode || "check", ["check", "check-and-fix"], "format-gate.config.fixMode");
    var r = cfg.rules || {};
    if (r.tabIndentation !== undefined) {
      fsx.assertOneOf(r.tabIndentation, ["spaces", "tabs", "any"], "format-gate.config.rules.tabIndentation");
    }
    if (r.tabIndentation && r.tabIndentation !== "any" && r.indentWidth !== undefined) {
      fsx.assertPositiveInt(r.indentWidth, "format-gate.config.rules.indentWidth");
    }
    if (r.maxLineLength !== undefined && r.maxLineLength !== false) {
      fsx.assertPositiveInt(r.maxLineLength, "format-gate.config.rules.maxLineLength");
    }
    if (cfg.cacheRetention !== undefined) {
      fsx.assertPositiveInt(cfg.cacheRetention, "format-gate.config.cacheRetention");
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var root = ctx.paths.projectRoot;
    var mode = ctx.harness.fixMode ? "check-and-fix" : (cfg.fixMode || "check");
    var scopeKey = "format-gate|" + (cfg.include || []).join(",") + "|" + (cfg.exclude || []).join(",");
    var cacheFile = path.join(ctx.paths.locations.state,
      "format-cache." + fsx.sha1String(scopeKey).slice(0, 16) + ".json");

    var scan = lib.scanFiles({
      root: root,
      include: cfg.include,
      exclude: cfg.exclude,
      rules: cfg.rules,
      cacheFile: cacheFile,
      mode: mode === "check" ? "check" : "fix"
    });

    /* Scope-cache retention: orphaned caches from other include/exclude
       scopes (config history, one-off flag runs) age out — bounded state,
       the same posture as report and log retention. */
    var swept = lib.sweepScopeCaches(cacheFile, cfg.cacheRetention);

    if (mode === "check" || scan.violations.length === 0) {
      if (scan.violations.length === 0) {
        return {
          status: "pass",
          summary: scan.files + " files clean (" + scan.cacheHits + " cached, " + scan.computed + " computed)" +
            (swept.length ? "; swept " + swept.length + " stale scope cache(s)" : ""),
          metrics: { files: scan.files, cacheHits: scan.cacheHits, computed: scan.computed },
          findings: scan.violations
        };
      }
      var byRule = {};
      scan.violations.forEach(function (v) { byRule[v.checkId] = (byRule[v.checkId] || 0) + 1; });
      var parts = Object.keys(byRule).sort().map(function (r) { return r + " x" + byRule[r]; });
      return {
        status: "fail",
        summary: scan.violations.length + " violation(s) in " + scan.files + " files: " + parts.join(", ") +
          " — run with --fix (every rewrite is backup-guarded)",
        metrics: { files: scan.files, violations: scan.violations.length },
        findings: scan.violations
      };
    }

    /* Fix mode with violations: guard first (byte-verified), then fix —
       only the files the check pass found dirty (no re-walk, no
       re-scan of clean files). */
    var dirty = {};
    scan.violations.forEach(function (v) { if (v.checkId !== "READ") dirty[v.file] = true; });
    var guardFiles = Object.keys(dirty).map(function (rel) { return path.join(root, rel); });
    var guard = ctx.services.backup.guardFiles({
      guardDir: path.join(ctx.paths.locations.backups, "guard"),
      runId: ctx.harness.runId,
      files: guardFiles
    });
    var fixed = lib.fixFiles({ root: root, files: Object.keys(dirty), rules: cfg.rules });

    /* Re-scan: what stands after the run is what was verified. */
    var rescan = lib.scanFiles({
      root: root,
      include: cfg.include,
      exclude: cfg.exclude,
      rules: cfg.rules,
      cacheFile: cacheFile,
      mode: "check"
    });
    if (rescan.violations.length > 0) {
      return {
        status: "fail",
        summary: "fixed " + fixed.length + " file(s) but " + rescan.violations.length +
          " violation(s) remain (maxLineLength is reported, never auto-fixed)",
        metrics: { files: scan.files, fixed: fixed.length, remaining: rescan.violations.length },
        findings: rescan.violations
      };
    }
    return {
      status: "pass",
      summary: "fixed " + fixed.length + " file(s) (guarded " + guard.files + " first); re-scan clean",
      metrics: { files: scan.files, fixed: fixed.length, guarded: guard.files },
      findings: scan.violations
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
