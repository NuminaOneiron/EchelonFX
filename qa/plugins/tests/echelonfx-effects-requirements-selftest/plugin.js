"use strict";
/* Managed ReShade test plugin: EchelonFX effect-level requirements and cross-effect consistency self-tests. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "echelonfx-effects-requirements-selftest",
  kind: "test",
  version: "1.0.0",
  description: "EchelonFX effect-level requirements and cross-effect consistency self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
