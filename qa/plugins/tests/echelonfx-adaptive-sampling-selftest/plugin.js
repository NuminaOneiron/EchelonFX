"use strict";
/* Managed ReShade test plugin: Adaptive sampling contracts and selector invariants self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-adaptive-sampling-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Adaptive sampling contracts and selector invariants self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
