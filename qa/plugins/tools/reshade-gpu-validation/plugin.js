"use strict";
/* First-class ReShade tool plugin: Capability-gated ReShade GPU execution and backend validation. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "reshade-gpu-validation",
  kind: "tool",
  version: "1.0.0",
  description: "Capability-gated ReShade GPU execution and backend validation"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
