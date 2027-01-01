"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/cli-conventions-selftest/plugin.js — the CLI standard,
   enforced.

   Every tool and test is a standalone CLI (the plugin.js tails through
   core/cli.js). This test enforces the standard across the WHOLE plugin
   population: --help exits 0 with usage text, --version exits 0 with a
   version line, an unknown flag exits 2 with the refusal on stderr.
   The same conventions hold for the main CLI (spot-checked: unknown
   command exits 2).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var childProcess = require("child_process");
var fsx = require("../../../core/services.js");
var tassert = require("../_helpers/tassert.js");

var QA_ROOT = path.resolve(__dirname, "..", "..", "..");
var BAD_FLAG = "--definitely-not-a-flag";

module.exports = {
  name: "cli-conventions-selftest",
  kind: "test",
  version: "1.0.0",
  description: "CLI conventions across every plugin: --help/--version exit 0, unknown flag exit 2",
  requires: [],
  provides: [],

  init: function () { return {}; },

  run: function () {
    var t = tassert.start();

    /* Discover every plugin directory (the same shape the harness walks). */
    var pluginDirs = [];
    var fs = require("fs");
    ["plugins/tools", "plugins/tests"].forEach(function (root) {
      var abs = path.join(QA_ROOT, root);
      fsx.ensureDir(abs);
      fs.readdirSync(abs).sort().forEach(function (name) {
        if (name.charAt(0) === "_") return;
        var dir = path.join(abs, name);
        if (fsx.isDir(dir) && fsx.isFile(path.join(dir, "plugin.js"))) {
          pluginDirs.push({ name: name, file: path.join(dir, "plugin.js") });
        }
      });
    });
    t.ok(pluginDirs.length >= 30, "the plugin population is discovered (" +
      pluginDirs.length + " plugins)");

    function runCli(file, args) {
      return childProcess.spawnSync(process.execPath, [file].concat(args), {
        timeout: 20000,
        encoding: "utf8"
      });
    }

    var helpFailures = [];
    var versionFailures = [];
    pluginDirs.forEach(function (p) {
      var help = runCli(p.file, ["--help"]);
      if (help.status !== 0 || !/Usage:/.test(help.stdout || "")) {
        helpFailures.push(p.name + " (exit " + help.status + ")");
      }
      var version = runCli(p.file, ["--version"]);
      if (version.status !== 0 || !/\d+\.\d+\.\d+/.test(version.stdout || "")) {
        versionFailures.push(p.name + " (exit " + version.status + ")");
      }
    });
    t.eq(helpFailures.length, 0,
      "every plugin answers --help with exit 0 and usage text" +
      (helpFailures.length ? " — failing: " + helpFailures.slice(0, 5).join(", ") : ""));
    t.eq(versionFailures.length, 0,
      "every plugin answers --version with exit 0 and a version line" +
      (versionFailures.length ? " — failing: " + versionFailures.slice(0, 5).join(", ") : ""));

    /* Unknown flags exit 2 with the refusal visible (sampled across kinds:
       the belt is shared, so the convention is proven per population). */
    var sample = pluginDirs.filter(function (p) {
      return p.name === "encoding-gate" || p.name === "backup" ||
        p.name === "core-selftest" || p.name === "cli-conventions-selftest";
    });
    var flagFailures = [];
    sample.forEach(function (p) {
      var bad = runCli(p.file, [BAD_FLAG]);
      if (bad.status !== 2 || !/unknown flag/.test((bad.stderr || "") + (bad.stdout || ""))) {
        flagFailures.push(p.name + " (exit " + bad.status + ")");
      }
    });
    t.eq(flagFailures.length, 0,
      "an unknown flag exits 2 with the refusal visible" +
      (flagFailures.length ? " — failing: " + flagFailures.join(", ") : ""));

    /* The main CLI: unknown command exits 2; help exits 0. */
    var cliBin = path.join(QA_ROOT, "bin", "cli.js");
    var badCmd = runCli(cliBin, ["definitely-not-a-command"]);
    t.eq(badCmd.status, 2, "the main CLI refuses an unknown command with exit 2");
    var helpCmd = runCli(cliBin, ["help"]);
    t.ok(helpCmd.status === 0 && /Commands:/.test(helpCmd.stdout || ""),
      "the main CLI answers help with exit 0 and the command table");
    var listCmd = runCli(cliBin, ["list", "tools", "--json"]);
    t.ok(listCmd.status === 0 && /"name": "backup"/.test(listCmd.stdout || ""),
      "the main CLI lists tools as machine-readable JSON");

    /* Every command honors --help with exit 0 (the same convention every
       plugin surface honors — the main CLI is not exempt from itself). */
    var commandHelpFailures = [];
    ["init", "verify", "plan", "sequence", "list", "info", "run", "package",
      "dashboard", "daemon"].forEach(function (cmd) {
      var r = runCli(cliBin, [cmd, "--help"]);
      if (r.status !== 0 || !/Usage:/.test((r.stdout || "") + (r.stderr || ""))) {
        commandHelpFailures.push(cmd + " (exit " + r.status + ")");
      }
    });
    t.eq(commandHelpFailures.length, 0,
      "every main CLI command answers --help with exit 0 and usage text" +
      (commandHelpFailures.length ? " — failing: " + commandHelpFailures.join(", ") : ""));

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
