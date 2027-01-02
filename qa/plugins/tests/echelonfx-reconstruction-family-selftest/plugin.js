"use strict";
/* Managed ReShade test plugin: Reconstruction-family controls and resource contract self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-reconstruction-family-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Reconstruction-family controls and resource contract self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
