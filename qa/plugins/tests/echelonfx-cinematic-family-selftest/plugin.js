"use strict";
/* Managed ReShade test plugin: Cinematic-family control and override-scope contract self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-cinematic-family-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Cinematic-family control and override-scope contract self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
