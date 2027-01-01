"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/mutation-tester/plugin.js — the mutation tester plugin.

   Disabled by default: a campaign is expensive by design. No kill-suite
   or no target files configured is a reported skip. A surviving mutant
   (the kill-suite stays green on mutated code) is a finding: tests that
   cannot tell the mutant from the real code.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 420).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var lib = require("./lib.js");

module.exports = {
  name: "mutation-tester",
  kind: "tool",
  version: "1.0.0",
  description: "Mutation testing with the operator table as data: AST sites, sandboxed mutants, kill-suite contract",
  requires: ["sandbox", "test-runner"],
  provides: ["mutation-tester"],
  cli: {
    options: [
      { name: "max-mutants", type: "value", target: "maxMutants", description: "campaign size cap", parse: "int" },
      { name: "include", type: "array", target: "include", description: "include globs (replaces the configured set)" },
      { name: "exclude", type: "array", target: "exclude", description: "exclude globs (replaces the configured set)" }
    ]
  },

  init: function () {
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    if (!cfg.suite || !cfg.suite.entry) {
      return {
        status: "skip",
        summary: "no kill-suite configured — mutants cannot be tested",
        metrics: { attempts: 0 }
      };
    }
    var matcher = fsx.makeMatcher(cfg.include || ["**/*.js"], cfg.exclude || []);
    var files = fsx.walkFiles(ctx.paths.projectRoot, {
      include: cfg.include || ["**/*.js"],
      exclude: cfg.exclude || []
    }).filter(matcher);
    if (!files.length) {
      return { status: "skip", summary: "no target files matched", metrics: { attempts: 0 } };
    }

    var res = lib.runCampaign({
      root: ctx.paths.projectRoot,
      files: files,
      operators: cfg.operators,
      maxMutants: cfg.maxMutants,
      sandboxDir: path.join(ctx.paths.locations.sandbox, ctx.harness.runId, "mutation-tester"),
      suite: cfg.suite,
      mutantEnv: cfg.mutantEnv
    });

    if (res.attempts === 0) {
      return {
        status: "pass",
        summary: "0 mutation sites found in " + files.length + " file(s) — nothing to test",
        metrics: { attempts: 0, files: files.length }
      };
    }
    if (!res.survivors.length) {
      return {
        status: "pass",
        summary: res.attempts + " mutant(s): all killed (" + res.errored + " kill-attempt error(s))",
        metrics: { attempts: res.attempts, killed: res.killed, errored: res.errored, survivors: 0 }
      };
    }
    var first = res.survivors[0];
    return {
      status: "fail",
      summary: res.survivors.length + " surviving mutant(s) of " + res.attempts + " — first: " +
        first.file + ":" + first.line + " " + first.kind + ": " + first.evidence,
      metrics: { attempts: res.attempts, killed: res.killed, errored: res.errored, survivors: res.survivors.length }
    };
  },

  cleanup: function (ctx) {
    /* The mutant sandbox is transient by definition. */
    var dir = path.join(ctx.paths.locations.sandbox, ctx.harness.runId, "mutation-tester");
    if (fsx.pathExists(dir)) fsx.rmrf(dir);
    return { released: true };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
