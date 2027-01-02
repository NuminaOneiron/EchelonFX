"use strict";
/* First-class ReShade tool plugin: Rendered-image comparison, equivalence checks and shader regression validation. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "reshade-visual-regression",
  kind: "tool",
  version: "1.0.0",
  description: "Rendered-image comparison, equivalence checks and shader regression validation"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
