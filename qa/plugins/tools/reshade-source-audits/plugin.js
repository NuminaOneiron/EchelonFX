"use strict";
/* First-class ReShade tool plugin: EchelonFX shader source, UI and algorithm-family contract audits. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "reshade-source-audits",
  kind: "tool",
  version: "1.0.0",
  description: "EchelonFX shader source, UI and algorithm-family contract audits"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
