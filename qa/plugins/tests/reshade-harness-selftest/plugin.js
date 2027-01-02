"use strict";
/* Managed ReShade test plugin: ReShade FX compiler and shader-harness internal self-test suite. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "reshade-harness-selftest",
  kind: "test",
  version: "1.0.0",
  description: "ReShade FX compiler and shader-harness internal self-test suite"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
