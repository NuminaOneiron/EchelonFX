"use strict";
/* Managed ReShade test plugin: Detail-family quality, overrides and numerical contract self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-detail-family-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Detail-family quality, overrides and numerical contract self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
