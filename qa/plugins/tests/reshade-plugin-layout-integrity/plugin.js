"use strict";
/* Verifies the live repository uses only the managed ReShade plugin layout. */
var layout = require("../../_helpers/reshade-plugin-layout.js");
module.exports = {
  name: "reshade-plugin-layout-integrity",
  kind: "test",
  version: "1.0.0",
  description: "Live ReShade tool and test plugin discovery, paths and workflow integrity",
  requires: ["reshade-plugin-layout-selftest"],
  provides: [],
  init: function () { return {}; },
  run: function (ctx) {
    var result = layout.verify(ctx.paths.projectRoot);
    var first = result.errors.length ? " — " + result.errors[0] : "";
    return {
      status: result.errors.length ? "fail" : "pass",
      summary: result.checks + " layout contract(s), " + result.errors.length + " failure(s)" + first,
      metrics: { checks: result.checks, failed: result.errors.length }
    };
  }
};
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
