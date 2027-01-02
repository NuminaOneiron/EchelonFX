"use strict";
/* First-class ReShade tool plugin: EchelonFX texture, catalog, generated-atlas and unused-asset validation. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "reshade-asset-pipeline",
  kind: "tool",
  version: "1.0.0",
  description: "EchelonFX texture, catalog, generated-atlas and unused-asset validation"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
