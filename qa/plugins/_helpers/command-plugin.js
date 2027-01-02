"use strict";
/*
 * qa/plugins/_helpers/command-plugin.js
 * Shared adapter for command-backed QA plugins.

   A command is still a first-class tool or test plugin: the QA harness owns
   discovery, dependency ordering, lifecycle, result validation and reports.
   This helper only adapts an existing bounded command suite to that contract.
*/
var runner = require("../tools/test-runner/lib.js");

function create(spec) {
  if (!spec || !spec.name || !spec.kind || !spec.description) {
    throw new Error("command-plugin requires name, kind and description");
  }
  if (spec.kind !== "tool" && spec.kind !== "test") {
    throw new Error("command-plugin kind must be tool or test");
  }

  return {
    name: spec.name,
    kind: spec.kind,
    version: spec.version || "1.0.0",
    description: spec.description,
    requires: spec.requires || [],
    provides: spec.provides || (spec.kind === "tool" ? [spec.name] : []),

    init: function () {
      return {};
    },

    run: function (ctx) {
      var cfg = ctx.config || {};
      var suites = spec.kind === "test"
        ? (cfg.suite ? [cfg.suite] : [])
        : (Array.isArray(cfg.commands) ? cfg.commands : []);

      if (!suites.length) {
        return {
          status: "skip",
          summary: spec.kind === "test" ? "test command is not configured" : "no commands configured",
          metrics: { commands: 0 }
        };
      }

      var res = runner.runSuites({
        suites: suites,
        projectRoot: ctx.paths.projectRoot,
        engine: cfg.engine
      });
      var counts = res.counts;
      var failed = counts.fail + counts.timeout + counts.error;
      var details = res.results.slice(0, 3).map(function (item) {
        return item.name + ": " + item.status + " (" + item.summary + ")";
      }).join("; ");
      var summary = res.results.length + " command(s): " + counts.pass +
        " passed, " + failed + " failed" + (details ? " — " + details : "");
      if (summary.length > 400) summary = summary.slice(0, 397) + "…";

      return {
        status: failed ? "fail" : "pass",
        summary: summary,
        metrics: {
          commands: res.results.length,
          passed: counts.pass,
          failed: counts.fail,
          timedOut: counts.timeout,
          errored: counts.error
        }
      };
    }
  };
}

module.exports = { create: create };
