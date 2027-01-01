"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/test-runner/plugin.js — the test-runner plugin (v2).

   Two modes, one contract:
   - suites (default): the configured project suites, each in a bounded
     subprocess (v1 semantics, unchanged);
   - sharded (opt-in): discovers test files by globs and runs them in
     greedy-LPT balanced shards under cumulative chunk boxes, with an
     incremental all-pass cache keyed by shard membership and stamped by
     a content-fingerprint generation — for projects with large suite
     counts.

   No suites and no sharding means skip (an empty test configuration is a
   valid state — reported, never silently green).

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 400).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "test-runner",
  kind: "tool",
  version: "2.1.0",
  description: "Bounded subprocess execution of project suites; optional greedy-LPT sharded mode",
  requires: ["sandbox"],
  provides: ["test-runner"],
  cli: {
    options: [
      { name: "shard", type: "flag", target: "sharding.enabled",
        description: "run the sharded mode instead of the configured suites" },
      { name: "include", type: "array", target: "sharding.include",
        description: "sharded-mode include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "sharding.exclude",
        description: "sharded-mode exclude globs (replaces the configured set)" },
      { name: "max-files-per-shard", type: "value", target: "sharding.maxFilesPerShard", description:
        "shard size cap", parse: "int" }
    ]
  },

  init: function (ctx) {
    var sh = (ctx.config && ctx.config.sharding) || {};
    if (sh.perFileTimeoutMs !== undefined) {
      fsx.assertPositiveInt(sh.perFileTimeoutMs, "test-runner.config.sharding.perFileTimeoutMs");
    }
    if (sh.chunkBudgetMs !== undefined) {
      fsx.assertPositiveInt(sh.chunkBudgetMs, "test-runner.config.sharding.chunkBudgetMs");
    }
    if (sh.cacheTtlMs !== undefined) {
      fsx.assertPositiveInt(sh.cacheTtlMs, "test-runner.config.sharding.cacheTtlMs");
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var res;
    var bad;
    var summary;
    var sh = cfg.sharding || {};

    if (sh.enabled) {
      var matcher = fsx.makeMatcher(sh.include || ["**/*.test.js"], sh.exclude || []);
      var files = fsx.walkFiles(ctx.paths.projectRoot, {
        include: sh.include || ["**/*.test.js"],
        exclude: sh.exclude || []
      }).filter(matcher);
      if (!files.length) {
        return { status: "skip", summary: "sharded mode: no test files discovered", metrics: { files: 0 } };
      }
      res = lib.runShardedSuites({
        root: ctx.paths.projectRoot,
        files: files,
        engine: cfg.engine,
        perFileTimeoutMs: sh.perFileTimeoutMs,
        chunkBudgetMs: sh.chunkBudgetMs,
        maxFilesPerShard: sh.maxFilesPerShard,
        maxShards: sh.maxShards,
        cacheFile: path.join(ctx.paths.locations.state, "test-runner-shard-cache.json"),
        cacheTtlMs: sh.cacheTtlMs
      });
      bad = res.counts.fail + res.counts.timeout + res.counts.error;
      summary = res.results.length + " file(s) in " + res.shards.length + " shard(s): " +
        res.counts.pass + " pass, " + bad + " red, " + res.fromCache + " served from cache";
      if (summary.length > 400) summary = summary.slice(0, 397) + "…";
      return {
        status: bad > 0 ? "fail" : "pass",
        summary: summary,
        metrics: {
          files: res.results.length,
          passed: res.counts.pass,
          failed: res.counts.fail,
          timedOut: res.counts.timeout,
          errored: res.counts.error,
          shards: res.shards.length,
          fromCache: res.fromCache
        }
      };
    }

    if (!cfg.suites || !cfg.suites.length) {
      return { status: "skip", summary: "no suites configured", metrics: { suites: 0 } };
    }
    res = lib.runSuites({
      suites: cfg.suites,
      projectRoot: ctx.paths.projectRoot,
      engine: cfg.engine
    });
    bad = res.counts.fail + res.counts.timeout + res.counts.error;
    var lines = res.results.map(function (r) {
      return r.name + ": " + r.status + " (" + r.summary + ")";
    });
    summary = res.results.length + " suite(s): " + res.counts.pass + " pass, " + bad + " red — " +
      lines.join("; ");
    if (summary.length > 400) summary = summary.slice(0, 397) + "…";
    return {
      status: bad > 0 ? "fail" : "pass",
      summary: summary,
      metrics: {
        suites: res.results.length,
        passed: res.counts.pass,
        failed: res.counts.fail,
        timedOut: res.counts.timeout,
        errored: res.counts.error
      }
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
