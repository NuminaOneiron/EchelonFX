"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/snapshot/plugin.js — the snapshot tool plugin.

   Run phase: capture every configured scope, write the manifests, cap the
   stores, and diff against the previous snapshot of the same scope (what
   changed since last time — added / removed / changed counts). Verify
   phase: re-read each latest manifest and recompute its digest — the
   artifact must be internally consistent.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 120).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "snapshot",
  kind: "tool",
  version: "1.0.0",
  description: "System snapshots: deterministic manifests, numeric-suffix ordering, caps, diff reporting",
  requires: [],
  provides: ["snapshot"],
  cli: {
    options: [
      { name: "retention", type: "value", target: "retention", description:
        "history retention cap per scope", parse: "int" }
    ]
  },

  init: function (ctx) {
    fsx.ensureDir(ctx.paths.locations.snapshots);
    /* Retention is validated loudly at the boundary — keep: 0 would wipe
       the whole history on every run and garbage would disable the cap
       (unbounded growth). Same assertPositiveInt discipline as backup. */
    fsx.assertPositiveInt(ctx.config.retention, "snapshot.config.retention");
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var base = ctx.paths.locations.snapshots;
    var summaryParts = [];
    var metrics = { scopes: cfg.scopes.length };
    var artifacts = [];

    cfg.scopes.forEach(function (scope) {
      var root = path.resolve(ctx.paths.qaRoot, scope.root);
      var dir = path.join(base, scope.name);
      var previous = lib.listSnapshots(dir);
      var prevManifest = previous.length ? lib.readSnapshot(dir, previous[previous.length - 1]) : null;

      var manifest = lib.capture({
        name: scope.name,
        root: root,
        include: scope.include,
        exclude: scope.exclude,
        runId: ctx.harness.runId
      });
      var written = lib.writeSnapshot({ dir: dir, manifest: manifest });
      var evicted = lib.capSnapshots({ dir: dir, keep: cfg.retention });

      metrics["files." + scope.name] = manifest.counts.files;
      metrics["bytes." + scope.name] = manifest.counts.bytes;
      artifacts.push(written.file);

      if (prevManifest) {
        var d = lib.diff(prevManifest, manifest);
        metrics["added." + scope.name] = d.added.length;
        metrics["removed." + scope.name] = d.removed.length;
        metrics["changed." + scope.name] = d.changed.length;
        /* Changes are observations, not failures — the snapshot records them. */
        summaryParts.push(scope.name + ": " + manifest.counts.files + " files (+" + d.added.length +
          " -" + d.removed.length + " ~" + d.changed.length + " vs previous)");
      } else {
        summaryParts.push(scope.name + ": baseline snapshot, " + manifest.counts.files + " files");
      }
      if (evicted.length) metrics["evicted." + scope.name] = evicted.length;
    });

    return {
      status: "pass",
      summary: summaryParts.join("; "),
      metrics: metrics,
      artifacts: artifacts
    };
  },

  verify: function (ctx) {
    var base = ctx.paths.locations.snapshots;
    var parts = [];
    var ok = true;
    ctx.config.scopes.forEach(function (scope) {
      var dir = path.join(base, scope.name);
      var list = lib.listSnapshots(dir);
      if (!list.length) {
        parts.push(scope.name + ": empty");
        return;
      }
      var latest = lib.readSnapshot(dir, list[list.length - 1]);
      if (!latest) {
        ok = false;
        parts.push(scope.name + ": latest manifest unreadable");
        return;
      }
      if (lib.digestOfManifest(latest) !== latest.digest) {
        ok = false;
        parts.push(scope.name + ": digest mismatch");
        return;
      }
      parts.push(scope.name + ": digest consistent (" + latest.counts.files + " files)");
    });
    return { status: ok ? "pass" : "fail", summary: "verify: " + parts.join("; ") };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
