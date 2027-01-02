"use strict";
/*
 * qa/plugins/tools/reshade-shader-harness/plugin.js
 * Exposes the ReShade FX compiler and shader-validation engine as a managed QA tool.
 */
var commandPlugin = require("../../_helpers/command-plugin.js");

module.exports = commandPlugin.create({
  name: "reshade-shader-harness",
  kind: "tool",
  version: "1.0.0",
  description: "ReShade FX compiler, permutation validator and shader-analysis harness"
});

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
