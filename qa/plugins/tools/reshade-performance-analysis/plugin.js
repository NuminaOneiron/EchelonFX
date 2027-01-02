"use strict";
/* First-class ReShade tool plugin: Shader cost, register-pressure, benchmark and warning-trend analysis. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "reshade-performance-analysis",
  kind: "tool",
  version: "1.0.0",
  description: "Shader cost, register-pressure, benchmark and warning-trend analysis"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
