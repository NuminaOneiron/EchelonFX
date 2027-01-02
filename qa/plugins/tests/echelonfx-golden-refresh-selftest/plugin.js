"use strict";
/* Managed ReShade test plugin: Regression golden promotion and refresh workflow self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-golden-refresh-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Regression golden promotion and refresh workflow self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
