"use strict";
/* Self-tests the reusable ReShade plugin-layout contract validator. */
var layout = require("../../_helpers/reshade-plugin-layout.js");
module.exports = {
  name: "reshade-plugin-layout-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Plugin-layout validator invariants and manifest classification",
  requires: [],
  provides: [],
  init: function () { return {}; },
  run: function () {
    var result = layout.selfTest();
    return {
      status: result.failures ? "fail" : "pass",
      summary: result.checks + " layout-validator assertion(s), " + result.failures + " failure(s)",
      metrics: { checks: result.checks, failed: result.failures }
    };
  }
};
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
