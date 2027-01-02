"use strict";
/* Managed ReShade test plugin: EchelonFX control presentation and UI contract self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-ui-contract-selftest",
  kind: "test",
  version: "1.0.0",
  description: "EchelonFX control presentation and UI contract self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
