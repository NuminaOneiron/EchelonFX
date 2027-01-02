"use strict";
/* Managed ReShade test plugin: Harness initialization remains idempotent and checkable. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "qa-harness-init-check",
  kind: "test",
  version: "1.0.0",
  description: "Harness initialization remains idempotent and checkable"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
