"use strict";
/* Managed ReShade test plugin: EchelonFX declared-resource and allocation-budget audit self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-resource-audit-selftest",
  kind: "test",
  version: "1.0.0",
  description: "EchelonFX declared-resource and allocation-budget audit self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
