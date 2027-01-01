"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/backup/plugin.js — the backup tool plugin.

   Protects the configured target globs with a content-addressed archive
   (dedupe by whole-set fingerprint, byte verification, version-major
   retention, revert refusal). The lib module is registered as the shared
   service so other plugins (format-gate's fix mode) can guard files through
   the exact same verified code path.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 100).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var lib = require("./lib.js");
var vcLib = require("../version-control/lib.js");

module.exports = {
  name: "backup",
  kind: "tool",
  version: "1.2.0",
  description: "Content-addressed backup: byte-verified objects, fingerprint dedupe, retention, revert refusal",
  requires: ["version-control"],
  provides: ["backup"],
  cli: {
    options: [
      { name: "no-include-qa", type: "flag", target: "includeQa",
        description: "do not force the qa/ folder into the protected scope", value: false },
      { name: "no-exclude-gitignore-dirs", type: "flag",
        target: "excludeGitignoreDirs",
        description: "do not exclude self-ignoring (.gitignore-carrying) directories", value: false },
      { name: "retention", type: "value", target: "retention", description: "archive retention cap", parse: "int" }
    ]
  },

  init: function (ctx) {
    fsx.ensureDir(ctx.paths.locations.backups);
    /* Retention and verify sampling are validated loudly — "abc" would
       silently disable eviction and a 0 would evict the version just
       written. */
    fsx.assertPositiveInt(ctx.config.retention, "backup.config.retention");
    fsx.assertPositiveInt(ctx.config.verifySampleCount, "backup.config.verifySampleCount");
    var service = {};
    Object.keys(lib).forEach(function (k) { service[k] = lib[k]; });
    /* The resolved protection scope and marker configuration, so consumers
       (patch-rollback, format-gate's guard) operate on exactly the domain
       backup protects. The scope is computed ONCE per run (a whole-tree
       walk for .gitignore detection) and reused by run(). The scope
       guarantees the qa folder in and keeps self-ignoring directories (a
       directly contained .gitignore — the runtime-locations convention)
       out of the archive. */
    service.scope = lib.protectionScope({
      projectRoot: ctx.paths.projectRoot,
      qaRoot: ctx.paths.qaRoot,
      include: ctx.config.include,
      exclude: ctx.config.exclude,
      includeQa: ctx.config.includeQa,
      /* The config key (and --no-exclude-gitignore-dirs target) is
         excludeGitignoreDirs; the lib parameter is excludeGitignoredDirs —
         the spelling the CLI writes and the spelling the lib reads must
         never drift apart again (the flag was dead for the mistyped key). */
      excludeGitignoredDirs: ctx.config.excludeGitignoreDirs
    });
    service.include = service.scope.include;
    service.exclude = service.scope.exclude;
    service.markerDir = ctx.config.markerDir || null;
    service.markerPattern = ctx.config.markerPattern || "vN";
    return { service: service };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var root = ctx.paths.projectRoot;
    var markerDir = cfg.markerDir ? path.resolve(ctx.paths.qaRoot, cfg.markerDir) : null;
    /* The init-time protection scope (qa folder guaranteed in,
       self-ignoring directories out) plus the marker files —
       version-control's sentinels, not protected content; a marker
       advance must never manufacture a second archive of identical
       content. */
    var scope = ctx.services.backup.scope;
    var exclude = scope.exclude.concat(
      markerDir ? vcLib.markerRelPaths({ markerDir: markerDir, pattern: cfg.markerPattern, root: root }) : []
    );
    var files = lib.collectFiles({ root: root, include: scope.include, exclude: exclude });
    if (!files.length) {
      return { status: "skip", summary: "no target files matched", metrics: { files: 0 } };
    }
    var res = lib.performBackup({
      root: root,
      files: files,
      storeDir: ctx.paths.locations.backups,
      markerDir: markerDir,
      markerPattern: cfg.markerPattern,
      keep: cfg.retention
    });
    if (res.blocked) {
      return { status: "fail", summary: "BLOCKED: " + res.reason, metrics: { files: files.length } };
    }
    if (!res.changed) {
      return {
        status: "pass",
        summary: "unchanged tree — v" + res.version + " stands, " + res.files + " files protected",
        metrics: {
          files: res.files, version: res.version, newObjects: 0,
          excludedGitignoredDirs: scope.gitignoredDirs
        }
      };
    }
    var suffix = res.evicted.length ? ", evicted " + res.evicted.length + " old versions" : "";
    if (scope.gitignoredDirs) suffix += ", " + scope.gitignoredDirs + " self-ignoring dir(s) excluded";
    return {
      status: "pass",
      summary: "v" + res.version + " archived: " + res.files + " files, " + res.newObjects +
        " new objects, byte-verified" + suffix,
      metrics: {
        files: res.files, version: res.version, newObjects: res.newObjects,
        evicted: res.evicted.length, gcObjects: res.gcObjects, verifiedBytes: res.verifiedBytes,
        excludedGitignoredDirs: scope.gitignoredDirs
      },
      artifacts: [path.join(ctx.paths.locations.backups, "versions")]
    };
  },

  verify: function (ctx) {
    var res = lib.verifyLatest({
      storeDir: ctx.paths.locations.backups,
      sampleCount: ctx.config.verifySampleCount
    });
    if (!res.ok) return { status: "fail", summary: "verify: " + res.reason };
    if (res.note) return { status: "skip", summary: "verify: " + res.note };
    return {
      status: "pass",
      summary: "verify: v" + res.version + " manifest re-read, " + res.sampled + "-object sample re-hashed clean"
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
