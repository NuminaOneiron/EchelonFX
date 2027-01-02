"use strict";
/* Managed ReShade test plugin: Color-family controls, implementation and resource contract self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-color-family-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Color-family controls, implementation and resource contract self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
