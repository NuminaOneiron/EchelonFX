"use strict";
/* Managed ReShade test plugin: EchelonFX source, catalog, and implementation contract self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-source-validator-selftest",
  kind: "test",
  version: "1.0.0",
  description: "EchelonFX source, catalog, and implementation contract self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
