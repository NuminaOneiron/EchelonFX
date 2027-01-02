"use strict";
/* Managed ReShade test plugin: EchelonFX presentation, group and control annotation self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-presentation-validator-selftest",
  kind: "test",
  version: "1.0.0",
  description: "EchelonFX presentation, group and control annotation self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
