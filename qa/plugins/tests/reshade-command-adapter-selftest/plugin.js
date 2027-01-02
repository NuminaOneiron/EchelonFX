"use strict";
/*
 * qa/plugins/tests/reshade-command-adapter-selftest/plugin.js
 * Exercises the command-backed plugin adapter's configuration contract.
 */
var commandPlugin = require("../../_helpers/command-plugin.js");

module.exports = {
  name: "reshade-command-adapter-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Command-plugin validation, argument safety and timeout-boundary self-tests",
  requires: [],
  provides: [],
  init: function () { return {}; },
  run: function () {
    var result = commandPlugin.selfTest();
    return {
      status: result.failures ? "fail" : "pass",
      summary: result.checks + " command-adapter assertion(s), " +
        result.failures + " failure(s)",
      metrics: { checks: result.checks, failed: result.failures }
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
