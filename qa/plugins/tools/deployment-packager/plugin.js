"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/deployment-packager/plugin.js — the deployable package.

   Self-hosted packaging: the harness ships its own zip (this tool built
   the archive you are reading about). The default configuration packages
   the qa/ tree (runtime store payloads excluded; the locations convention
   .gitignore markers kept) into a byte-deterministic archive — same tree,
   same bytes, every time — verified entry-by-entry before success is
   reported. Disabled by default (an operator tool: packaging on every
   verify would churn); run it through the CLI (qa package), which
   force-enables it for the invocation.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 490).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "deployment-packager",
  kind: "tool",
  version: "1.0.0",
  description: "Byte-deterministic deployable zip: scan universe + keep list, self-verified",
  requires: [],
  provides: ["deployment-packager"],
  cli: {
    options: [
      { name: "output", type: "value", target: "output",
        description: "archive output path ($PROJECT/$QA macros allowed)" },
      { name: "include", type: "array", target: "include",
        description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude",
        description: "exclude globs (replaces the configured set)" },
      { name: "keep", type: "array", target: "keep",
        description: "re-include globs (files under excluded trees that still ship)" }
    ]
  },

  init: function () {
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var result = lib.packageProject({
      root: ctx.paths.projectRoot,
      include: cfg.include,
      exclude: cfg.exclude,
      keep: cfg.keep,
      output: cfg.output /* $PROJECT/$QA macros expanded by config layering */
    });
    var mb = Math.round(result.bytes / 1024) / 1024;
    return {
      status: "pass",
      summary: result.entries + " file(s) packaged (" + mb.toFixed(2) + " MB, sha256 " +
        result.sha256.slice(0, 12) + "…) — byte-deterministic, verified",
      metrics: { entries: result.entries, bytes: result.bytes },
      artifacts: [result.file]
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
