#!/usr/bin/env node
"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/bin/init.js — autonomous initialization entry.

   Reads qa/qa.json, validates every discovered plugin against the contract,
   resolves and creates the configured locations (backup / sandbox / snapshot
   / vc / state / logs — each with its own JSON configuration), seeds the
   state store, and prints the planned execution sequence.

   Idempotent: running it any number of times converges to the same state —
   this is what lets the harness be dropped into any project and initialized
   without ceremony.

   Usage:  node qa/bin/init.js [--json] [--quiet] [--check]
   Exit codes: 0 ok · 1 check failed · 2 usage/config/contract error
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../core/services.js");
var harnessLib = require("../core/harness.js");
var cliLib = require("../core/cli.js");

var SPECS = { json: "flag", quiet: "flag", check: "flag", help: "flag", version: "flag" };

var HELP = [
  "qa/bin/init.js — autonomous initialization of the QA harness.",
  "",
  "Validates plugin wiring, creates configured locations, seeds state,",
  "prints the planned sequence. Idempotent — run it any time.",
  "",
  "Usage:",
  "  node qa/bin/init.js [--json] [--quiet] [--check]",
  "",
  "Flags:",
  "  --json     machine-readable output",
  "  --quiet    exit code only",
  "  --check    validate wiring WITHOUT writing anything",
  "  --help     this text",
  "  --version  harness version",
  "",
  "Exit codes: 0 ok · 1 check failed · 2 usage/config/contract error"
].join("\n");

function main() {
  var parsed = fsx.parseArgs(process.argv.slice(2), SPECS);
  if (parsed.errors.length) {
    process.stderr.write("qa init: usage errors:\n");
    parsed.errors.forEach(function (e) { process.stderr.write("  - " + e + "\n"); });
    process.stderr.write("Run with --help.\n");
    process.exit(2);
  }
  if (parsed.flags.help) {
    process.stdout.write(HELP + "\n");
    process.exit(0);
  }
  if (parsed.flags.version) {
    process.stdout.write("universal-qa-harness " +
      cliLib.harnessVersion(path.resolve(__dirname, "..")) + "\n");
    process.exit(0);
  }
  var qaRoot = path.resolve(__dirname, "..");
  var harness = harnessLib.createHarness({ qaRoot: qaRoot });
  var res = harness.init({
    check: !!parsed.flags.check,
    json: !!parsed.flags.json,
    quiet: !!parsed.flags.quiet
  });
  process.exit(res.exitCode);
}

main();
