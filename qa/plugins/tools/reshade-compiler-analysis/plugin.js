"use strict";
/* First-class ReShade tool plugin: Compiler-facing shader semantics, portability, resource and control-flow audits. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "reshade-compiler-analysis",
  kind: "tool",
  version: "1.0.0",
  description: "Compiler-facing shader semantics, portability, resource and control-flow audits"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
