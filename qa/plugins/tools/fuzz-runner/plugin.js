"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/fuzz-runner/plugin.js — seeded fuzz campaigns.

   Deterministic property testing of the harness's own pure belts (the
   glob matcher and the config sortKeys/deepMerge) plus a sandbox
   round-trip campaign (seeded valid programs executed under node). Same
   seed → same ops → same verdict, on every platform — a violation prints
   its seed and reproduces with --seed N.

   The service exposes the seeded-RNG surface (makeRng, deriveSubseed,
   isValidSeed) and the campaign driver for every other tool and test —
   the canonical seed home (zero-dependency).

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 480).
   ───────────────────────────────────────────────────────────────────────────── */

var lib = require("./lib.js");

module.exports = {
  name: "fuzz-runner",
  kind: "tool",
  version: "1.0.0",
  description: "Seeded fuzz campaigns over the harness belts + sandbox round-trips (deterministic)",
  requires: ["sandbox"],
  provides: ["fuzz-runner", "seed"],
  cli: {
    options: [
      { name: "seed", type: "value", target: "seed",
        description: "campaign seed (same seed reproduces the same ops)" },
      { name: "iterations", type: "value", target: "iterations",
        description: "iterations per property campaign", parse: "int" },
      { name: "programs", type: "value", target: "programs",
        description: "sandbox round-trip program count", parse: "int" }
    ]
  },

  init: function (ctx) {
    var cfg = ctx.config;
    if (cfg.seed !== undefined && !lib.isValidSeed(String(cfg.seed))) {
      throw new Error("fuzz-runner: seed must be a non-negative decimal integer, got " +
        JSON.stringify(cfg.seed));
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var seed = cfg.seed !== undefined ? Number(cfg.seed) : lib.DEFAULT_SEED;

    var glob = lib.globMatcherCampaign(cfg.iterations, seed);
    var config = lib.configBeltCampaign(cfg.iterations, lib.deriveSubseed(seed, 1, 0));
    var violations = glob.violations.concat(config.violations);

    var slotDir = ctx.services.sandbox.allocate({
      baseDir: ctx.paths.locations.sandbox,
      runId: ctx.harness.runId,
      id: "fuzz-runner"
    });
    var sandboxRun = lib.sandboxProgramCampaign({
      dir: slotDir,
      count: cfg.programs,
      seed: lib.deriveSubseed(seed, 2, 0)
    });
    sandboxRun.results.forEach(function (r) {
      if (r.status !== 0) {
        violations.push({
          iteration: null, phase: "sandbox", op: r.program,
          error: r.error, seed: sandboxRun.seed
        });
      }
    });

    if (violations.length) {
      var sample = violations[0];
      var summary = violations.length + " violation(s) — first: [" + sample.phase + "] " +
        sample.error + " (seed " + sample.seed + ")";
      if (summary.length > 400) summary = summary.slice(0, 397) + "…";
      return {
        status: "fail",
        summary: summary,
        metrics: { violations: violations.length, iterations: cfg.iterations,
          programs: cfg.programs }
      };
    }
    return {
      status: "pass",
      summary: cfg.iterations + " iteration(s) x2 campaigns + " + cfg.programs +
        " sandbox program(s) — 0 violations (seed " + seed + ")",
      metrics: {
        iterations: cfg.iterations, programs: cfg.programs,
        violations: 0
      }
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
