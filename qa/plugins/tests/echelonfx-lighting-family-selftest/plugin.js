"use strict";
/* Managed ReShade test plugin: Lighting-family controls, selector and resource contract self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-lighting-family-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Lighting-family controls, selector and resource contract self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
