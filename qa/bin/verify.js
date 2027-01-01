#!/usr/bin/env node
"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/bin/verify.js — the full managed run.

   Orchestrates every active plugin through the managed lifecycle
   (init -> run -> verify -> finalize -> cleanup -> report) in the planned
   deterministic sequence, writes the JSON run report, and exits with the
   verdict. One run at a time (run lock); a failing plugin never aborts the
   run — it goes red in the aggregate.

   Usage:  node qa/bin/verify.js [--json] [--quiet] [--plan] [--fix]
                                  [--label NAME] [--only a,b] [--force]
   Exit codes: 0 all green · 1 findings/failures · 2 usage/config/contract
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../core/services.js");
var harnessLib = require("../core/harness.js");
var cliLib = require("../core/cli.js");

var SPECS = {
  json: "flag", quiet: "flag", plan: "flag", fix: "flag", force: "flag",
  label: "value", only: "value", "project-root": "value", help: "flag", version: "flag"
};

var HELP = [
  "qa/bin/verify.js — run the full managed plugin sequence.",
  "",
  "Usage:",
  "  node qa/bin/verify.js [--json] [--quiet] [--plan] [--fix] [--force]",
  "                         [--label NAME] [--only a,b]",
  "",
  "Flags:",
  "  --json        machine-readable run report on stdout",
  "  --quiet       exit code only",
  "  --plan        print the planned sequence and exit (no run)",
  "  --fix         harness fix mode (format-gate switches to check-and-fix;",
  "                every mutation is preceded by a byte-verified backup guard)",
  "  --force       steal a LIVE run lock (a dead holder is always reclaimed;",
  "                a live holder refuses without it — a long legitimate run is",
  "                never hijacked by the age heuristic)",
  "  --label NAME  attach a label to the run report",
  "  --only a,b    run only the named plugins plus their requirements",
  "  --project-root PATH",
  "                pin the adopting project root instead of the climb",
  "                (marker/package.json) — layer 1 of root anchoring",
  "  --help        this text",
  "  --version     harness version",
  "",
  "Exit codes: 0 all green · 1 findings/failures · 2 usage/config/contract"
].join("\n");

function main() {
  var parsed = fsx.parseArgs(process.argv.slice(2), SPECS);
  if (parsed.errors.length) {
    process.stderr.write("qa verify: usage errors:\n");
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
  var only = null;
  if (parsed.values.only !== undefined) {
    only = parsed.values.only.split(",").map(function (s) { return s.trim(); }).filter(Boolean);
    if (!only.length) only = null;
  }
  var qaRoot = path.resolve(__dirname, "..");
  var harness = harnessLib.createHarness({
    qaRoot: qaRoot,
    projectRoot: parsed.values["project-root"],
    onNotice: function (msg) { if (!parsed.flags.quiet && !parsed.flags.json) process.stderr.write(msg + "\n"); }
  });
  var res = harness.run({
    label: parsed.values.label !== undefined ? parsed.values.label : null,
    only: only,
    fix: !!parsed.flags.fix,
    force: !!parsed.flags.force,
    planOnly: !!parsed.flags.plan,
    json: !!parsed.flags.json,
    quiet: !!parsed.flags.quiet
  });
  process.exit(res.exitCode);
}

main();
