"use strict";
/* ReShade shader compiler and validation package, exposed as a managed tool. */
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
