"use strict";
/* Test plugin for GPU vendor classification and physical-device selection. */
var commandPlugin = require("../../_helpers/command-plugin.js");
module.exports = commandPlugin.create({
  name: "reshade-gpu-detection-selftest",
  kind: "test",
  version: "1.0.0",
  description: "NVIDIA/AMD Vulkan device detection and GPU selection self-tests"
});
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
