"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/optional-hook-selftest/plugin.js — optional hook parity.

   This deliberately returns no result from verify/finalize/commit. The hooks
   are still executed, but their result is optional by the shared contract.
   A runtime that mistakenly validates null as a result will mark this plugin
   as an error and fail the full self-test run.
   ───────────────────────────────────────────────────────────────────────────── */

module.exports = {
  name: "optional-hook-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Pins the result-optional semantics of verify, finalize, and commit hooks",
  requires: [],
  provides: [],

  init: function () {},
  run: function () {
    return { status: "pass", summary: "optional lifecycle hooks are exercised" };
  },
  verify: function () { return null; },
  finalize: function () { return null; },
  commit: function () { return null; }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
