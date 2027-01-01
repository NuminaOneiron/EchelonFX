"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/sandbox/plugin.js — the sandbox tool plugin.

   Run phase: health probe (allocate -> write -> read-back -> release, timed)
   plus a janitor sweep of age-stale run directories. Cleanup phase releases
   every slot of the current run — sandboxes are transient by definition.

   The lib module is registered as the shared service: test plugins stage
   their fixtures through it, so nothing in this harness creates scratch
   directories ad hoc.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 110).
   ───────────────────────────────────────────────────────────────────────────── */

var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "sandbox",
  kind: "tool",
  version: "1.1.0",
  description: "Transient operational directories: strict allocation, verbatim staging, release, sweep",
  requires: [],
  provides: ["sandbox"],

  init: function (ctx) {
    fsx.ensureDir(ctx.paths.locations.sandbox);
    var cfg = ctx.config;
    if (cfg.sweepMaxAgeMs !== undefined) {
      fsx.assertPositiveInt(cfg.sweepMaxAgeMs, "sandbox.config.sweepMaxAgeMs");
    }
    if (cfg.sweepMaxCount !== undefined) {
      fsx.assertPositiveInt(cfg.sweepMaxCount, "sandbox.config.sweepMaxCount");
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var baseDir = ctx.paths.locations.sandbox;
    var probe = lib.probe({ baseDir: baseDir, runId: ctx.harness.runId });
    if (!probe.ok) {
      return { status: "fail", summary: "sandbox probe failed (allocate/write/read/release round-trip)" };
    }
    var sweepRes = lib.sweep({
      baseDir: baseDir,
      keepRunIds: [ctx.harness.runId],
      maxAgeMs: cfg.sweepMaxAgeMs,
      maxCount: cfg.sweepMaxCount
    });
    return {
      status: "pass",
      summary: "probe round-trip " + probe.roundTripMs + "ms; sweep: " +
        sweepRes.swept + " stale swept, " + sweepRes.kept + " kept",
      metrics: {
        probeRoundTripMs: probe.roundTripMs,
        swept: sweepRes.swept,
        kept: sweepRes.kept
      }
    };
  },

  cleanup: function (ctx) {
    var res = lib.releaseRun({ baseDir: ctx.paths.locations.sandbox, runId: ctx.harness.runId });
    if (res.released) {
      ctx.logger.info("after-run cleanup: run sandbox released");
    } else if (res.alreadyGone) {
      ctx.logger.info("after-run cleanup: nothing to release (already gone)");
    } else {
      /* A sandbox that survived its own release is a real failure —
       reported as such, never misread as "nothing to release". */
      ctx.logger.warn("after-run cleanup: run sandbox SURVIVED release (will be swept by age)");
    }
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
