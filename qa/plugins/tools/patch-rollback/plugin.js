"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/patch-rollback/plugin.js — the patch rollback plugin.

   Disabled by default: an operator tool, not a run gate. When enabled it
   reports the rollback plan (mode "plan-only": how the tree differs from
   the target backup version, per-file ops against target bytes) and,
   only under an explicit mode "apply" configuration, executes it —
   guarded through the backup service first (a rollback must itself be
   recoverable), sha-verified per file, and re-planned to all-identical
   afterwards. (Patch text itself is computed only in apply mode — the
   plan names what differs, the apply computes how.)

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 210).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var lib = require("./lib.js");
var vcLib = require("../version-control/lib.js");

module.exports = {
  name: "patch-rollback",
  kind: "tool",
  version: "1.1.0",
  description: "Patch-based rollback to a backup version: dmp patches, guarded, verified, re-planned identical",
  requires: ["backup"],
  provides: ["patch-rollback"],
  cli: {
    options: [
      { name: "target", type: "value", target: "target", description:
        "backup version to roll back to (latest or previous)" }
    ]
  },

  init: function (ctx) {
    fsx.ensureDir(ctx.paths.pluginState);
    var cfg = ctx.config;
    /* Mode and target are validated loudly — a typo in target must never
       fall through to "latest" on a destructive apply. */
    fsx.assertOneOf(cfg.mode || "plan-only", ["plan-only", "apply"], "patch-rollback.config.mode");
    if (cfg.target !== undefined) {
      fsx.assertOneOf(cfg.target, ["latest", "previous"], "patch-rollback.config.target");
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var planFile;
    /* The rollback domain is exactly the domain backup protects: the
       backup service's resolved include/exclude, plus the version marker
       files (version-control's sentinels — never archive content, so
       never rollback casualties). Computed at RUN time: the marker may
       have advanced earlier in this same sequence. */
    var backupService = ctx.services.backup;
    var root = ctx.paths.projectRoot;
    var scopeInclude = backupService.include || ["**"];
    var scopeExclude = (backupService.exclude || []).slice();
    if (backupService.markerDir) {
      var markerDir = path.resolve(ctx.paths.qaRoot, backupService.markerDir);
      scopeExclude = scopeExclude.concat(
        vcLib.markerRelPaths({ markerDir: markerDir, pattern: backupService.markerPattern, root: root })
      );
    }

    if (cfg.mode === "apply") {
      var res = lib.applyRollback({
        root: ctx.paths.projectRoot,
        storeDir: ctx.paths.locations.backups,
        target: cfg.target || "latest",
        include: scopeInclude,
        exclude: scopeExclude,
        guard: function (g) {
          ctx.services.backup.guardFiles({
            guardDir: g.guardDir,
            runId: g.runId,
            files: g.files
          });
        },
        guardDir: path.join(ctx.paths.locations.backups, "guard"),
        runId: ctx.harness.runId
      });
      if (res.error) return { status: "fail", summary: "apply refused: " + res.error };
      if (res.empty) return { status: "skip", summary: "apply: " + (res.note || "nothing to roll back to") };
      var patchBytes = res.applied.reduce(function (n, a) { return n + (a.patchBytes || 0); }, 0);
      planFile = path.join(ctx.paths.pluginState, "last-apply.json");
      fsx.writeJsonAtomic(planFile, { runId: ctx.harness.runId, plan: res.plan, applied: res.applied });
      return {
        status: "pass",
        summary: "rolled back to v" + res.plan.version + ": " + res.applied.length + " op(s), " +
          patchBytes + " patch bytes, guarded first, verified, re-plan all-identical",
        metrics: {
          version: res.plan.version,
          ops: res.applied.length,
          rewrites: res.plan.rewrites,
          creates: res.plan.creates,
          deletes: res.plan.deletes,
          patchBytes: patchBytes
        },
        artifacts: [planFile]
      };
    }

    var plan = lib.planRollback({
      root: ctx.paths.projectRoot,
      storeDir: ctx.paths.locations.backups,
      target: cfg.target || "latest",
      include: scopeInclude,
      exclude: scopeExclude
    });
    if (plan.error) return { status: "fail", summary: "plan refused: " + plan.error };
    if (plan.empty) {
      return {
        status: "skip",
        summary: "plan-only: " + (plan.note || "no versions archived — nothing to plan against")
      };
    }
    planFile = path.join(ctx.paths.pluginState, "last-plan.json");
    fsx.writeJsonAtomic(planFile, { runId: ctx.harness.runId, plan: plan });
    if (plan.rewrites + plan.creates + plan.deletes === 0) {
      return {
        status: "pass",
        summary: "plan-only vs v" + plan.version + ": tree is already identical",
        metrics: { version: plan.version, identical: plan.identical, rewrites: 0, creates: 0, deletes: 0 },
        artifacts: [planFile]
      };
    }
    return {
      status: "pass",
      summary: "plan-only vs v" + plan.version + ": " + plan.rewrites + " rewrite(s), " +
        plan.creates + " create(s), " + plan.deletes + " delete(s), " +
        plan.identical + " identical (apply requires mode apply)",
      metrics: {
        version: plan.version,
        identical: plan.identical,
        rewrites: plan.rewrites,
        creates: plan.creates,
        deletes: plan.deletes
      },
      artifacts: [planFile]
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
