"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/_helpers/execution-fixture/plugin.js — the plugin-host
   fixture. Not a plugin (underscore dirs are skipped by discovery); it exists
   so execution-mode-selftest can drive qa/core/plugin-host.js against a tiny
   contract-shaped module, and so the mini harness deployments stage a real
   plugin file without hand-writing a second copy. Behavior is selected by
   ctx.config.case:
     ok             standard pass result plus two buffered log lines
     long-summary   returns a 500-char summary (the host's central clamp)
     throw          logs first, then throws (error envelope, nonzero exit)
     unserializable run() returns a circular object (serialization refusal)
     stdout-garbage writes raw garbage to fd 1 (parseEnvelope must refuse)
     stdout-noise   process.stdout.write noise (the host diverts it to stderr)
     sleep          busy-waits ~2 s (per-phase timeout enforcement)
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");

function runCase(ctx) {
  var kase = ctx.config && ctx.config.case ? ctx.config.case : "ok";
  if (kase === "throw") {
    ctx.logger.info("about to throw");
    throw new Error("boom-from-fixture");
  }
  if (kase === "unserializable") {
    var circular = { status: "pass", summary: "circular" };
    circular.self = circular;
    return circular;
  }
  if (kase === "stdout-garbage") {
    fs.writeSync(1, "GARBAGE-NOT-JSON\n");
    return { status: "pass", summary: "garbage on stdout" };
  }
  if (kase === "stdout-noise") {
    process.stdout.write("stdout noise line\n");
    return { status: "pass", summary: "stdout noise diverted" };
  }
  if (kase === "sleep") {
    var until = Date.now() + 2000;
    while (Date.now() < until) { /* deliberate spin for the timeout test */ }
    return { status: "pass", summary: "slept" };
  }
  if (kase === "long-summary") {
    return { status: "pass", summary: new Array(501).join("z"), metrics: { n: 1 } };
  }
  ctx.logger.info("fixture run log");
  ctx.logger.warn("fixture warn log");
  return { status: "pass", summary: "fixture ran", metrics: { n: 1 } };
}

module.exports = {
  name: "execution-fixture",
  kind: "test",
  version: "1.0.0",
  description: "Plugin-host envelope fixture for execution-mode-selftest (never discovered)",
  requires: [],
  provides: [],
  init: function (ctx) {
    return { case: ctx.config && ctx.config.case ? ctx.config.case : "ok" };
  },
  run: function (ctx) {
    return runCase(ctx);
  }
};
