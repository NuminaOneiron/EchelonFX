#!/usr/bin/env node
"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/bin/cli.js — the CLI entry point for the entire harness.

   One dispatch surface over core/harness.js: inspection commands (list,
   info, plan, sequence) run on the harness's own prepare() — the exact
   same discovery, configuration layering, and sequencing a real run uses —
   and execution commands (init, verify, run) go through the harness's
   managed lifecycle. Long-running surfaces (dashboard, daemon) spawn their
   bins as children; packaging is the deployment-packager tool run through
   the standard `run` path.

   Every tool and test is ALSO a standalone CLI (plugin.js tails call
   core/cli.js standalone()) with the same conventions: --help/--version
   exit 0, unknown flags exit 2, --json machine output.

   Usage:  node qa/bin/cli.js <command> [args]
   Commands: help · version · init · verify · plan · sequence · list ·
             info · run · package · diff · report · schema · changed ·
             dashboard · daemon
   Exit codes: 0 all green · 1 findings/failures · 2 usage/config/contract
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../core/services.js");
var cliLib = require("../core/cli.js");
var harnessLib = require("../core/harness.js");
var seqLib = require("../core/sequence.js");
var reportLib = require("../core/report.js");
var configLib = require("../core/config.js");
var diffLib = require("../core/diff.js");
var crossLib = require("../core/crossdiff.js");
var schemaLib = require("../core/schema.js");
var htmlLib = require("../core/report-html.js");
var manifestLib = require("../core/manifest.js");

var QA_ROOT = path.resolve(__dirname, "..");

var HELP = [
  "qa — the universal QA harness CLI.",
  "",
  "Usage:",
  "  node qa/bin/cli.js <command> [args]",
  "",
  "Commands:",
  "  help [command]        this help (or one command's detail)",
  "  version               harness version",
  "  init [--check]        autonomous initialization (idempotent)",
  "  verify [--fix] [--label NAME] [--only a,b] [--concurrency N] [--force]",
  "                        the full managed run (tools then tests)",
  "  plan                  print the planned sequence, no run",
  "  sequence              the planned execution order + skips (harness.js)",
  "  list [tools|tests]    every plugin with kind, version, priority, state",
  "  info <plugin>         manifest, merged config, CLI usage for one plugin",
  "  run <plugin> [flags]  run one plugin (its requirements come along);",
  "                        flags override its config (--help per plugin)",
  "  package [flags]       build the deployable zip (deployment-packager)",
  "  diff <A> <B>          findings diff between two run reports (new vs resolved);",
  "                        --cross compares two RUNTIME reports for parity",
  "  report <ref> [--html] print one run report (JSON, or a static HTML page)",
  "  schema                the master-config grammar as JSON Schema",
  "  changed               project files changed since the last full run",
  "  dashboard [--host H] [--port P]",
  "                        serve the dashboard (HTTP + SSE)",
  "  daemon [--once]       the continuous loop (or one tick)",
  "",
  "Standard flags: --help · --version · --json · --quiet on every command;",
  "                --project-root PATH pins the adopting project root (any",
  "                harness command) · --label NAME · --fix on run/verify/plan ·",
  "                --only a,b · --concurrency N (1..16) on verify/plan",
  "                --force on verify (steal a live run lock — operator override)",
  "Exit codes: 0 all green · 1 findings/failures · 2 usage/config/contract"
].join("\n");

/* The standard --version answer for every command surface: the same
   harness line the standalone bins print (one belt, no per-command
   copies — a command that accepts the flag answers with exactly this). */
function printHarnessVersion() {
  process.stdout.write("universal-qa-harness " + cliLib.harnessVersion(QA_ROOT) + "\n");
  process.exit(0);
}

var COMMAND_HELP = {
  init: [
    "init — autonomous initialization of the harness.",
    "",
    "Usage: node qa/bin/cli.js init [--check] [--json] [--quiet] [--version]",
    "Creates configured locations, seeds state, prints the plan. Idempotent.",
    "--check validates wiring WITHOUT writing anything."
  ].join("\n"),
  verify: [
    "verify — the full managed run.",
    "",
    "Usage: node qa/bin/cli.js verify [--fix] [--label NAME] [--only a,b] [--force]",
    "                               [--concurrency N] [--json] [--quiet] [--plan] [--version]",
    "Runs every active plugin through the managed lifecycle and exits with",
    "the aggregate verdict. --only narrows to named plugins + requirements.",
    "--force steals a LIVE run lock (a dead holder is always reclaimed; a",
    "live holder refuses without it — a long legitimate run is never hijacked).",
    "--concurrency N bounds the parallel run phase: subprocess-mode plugins of",
    "one dependency wave execute up to N at a time (clamped to 1..16, default",
    "1 — strictly sequential). Outcomes apply in plan order, so the report",
    "stays deterministic regardless of completion order."
  ].join("\n"),
  run: [
    "run — run one tool or test through the managed lifecycle.",
    "",
    "Usage: node qa/bin/cli.js run <plugin> [flags]",
    "The plugin's requirements come along automatically. Flags override its",
    "config (same layering everywhere: defaults < qa.json < flags).",
    "Per-plugin flags: node qa/bin/cli.js run <plugin> --help"
  ].join("\n"),
  list: [
    "list — every discovered plugin.",
    "",
    "Usage: node qa/bin/cli.js list [tools|tests] [--json] [--quiet] [--version]",
    "Name, kind, version, priority, enabled state, description — the same",
    "set a run would plan, in harness order. --json includes the merged",
    "configuration."
  ].join("\n"),
  sequence: [
    "sequence — the planned execution order and skips.",
    "",
    "Usage: node qa/bin/cli.js sequence [--json] [--quiet] [--version]",
    "The deterministic plan (kindOrder rank, priority, name) and every",
    "skip with its chained reason — computed by core/harness.js prepare(),",
    "the same pass a real run uses. No run, no writes."
  ].join("\n"),
  info: [
    "info — one plugin in full.",
    "",
    "Usage: node qa/bin/cli.js info <plugin> [--json]",
    "Manifest, merged configuration (defaults + qa.json tailoring), CLI",
    "options, and how to run it."
  ].join("\n"),
  package: [
    "package — build the deployable zip via the deployment-packager tool.",
    "",
    "Usage: node qa/bin/cli.js package [--output PATH] [flags]",
    "Runs the deployment-packager plugin (enabled for this invocation even",
    "when disabled by default). Flags are its own: --help lists them."
  ].join("\n"),
  plan: [
    "plan — the planned sequence, no run.",
    "",
    "Usage: node qa/bin/cli.js plan [--label NAME] [--only a,b] [--concurrency N] [--json] [--quiet] [--version]",
    "Everything verify computes before executing (discovery, config",
    "layering, sequencing, skip resolution) — printed, never run. The",
    "planning-relevant verify flags apply (--only, --label, --concurrency,",
    "--json, --quiet)."
  ].join("\n"),
  diff: [
    "diff — findings diff between two run reports.",
    "",
    "Usage: node qa/bin/cli.js diff <A> <B> [--cross] [--allow-spec-drift]",
    "                               [--json] [--quiet] [--version]",
    "       <A>/<B> are run ids (run-3, 3) or .json report paths.",
    "",
    "Default (run-vs-run): compares the persisted findings arrays of the two",
    "reports. Identity is (plugin, type, checkId, file, line) — evidence prose",
    "is excluded. added findings (present only in B) exit 1 — they are",
    "regressions; resolved-only diffs exit 0. Findings are capped per plugin",
    "at 500 in reports; a truncated side is flagged, never silently compared.",
    "The reports' harness.specDigest values must match (refusal, exit 2);",
    "--allow-spec-drift overrides, a missing digest only warns.",
    "",
    "--cross (runtime-vs-runtime): the two reports come from DIFFERENT",
    "runtimes over the same tree. Only plugins present in BOTH reports are",
    "compared (a runtime's own test family is absence, not evidence);",
    "findings under the mirrored qa/ tree are dropped on both sides;",
    "signature parity must be exact — any A-only/B-only signature exits 1."
  ].join("\n"),
  report: [
    "report — print one run report.",
    "",
    "Usage: node qa/bin/cli.js report <ref> [--html] [--json] [--quiet] [--version]",
    "<ref> is a run id (run-3, 3) or a .json report path. Default output is",
    "the report JSON. --html renders a self-contained static page (inline",
    "styles, entity-escaped, no scripts) for CI artifacts and archives."
  ].join("\n"),
  schema: [
    "schema — the master-config grammar as JSON Schema.",
    "",
    "Usage: node qa/bin/cli.js schema [--help] [--version] [--quiet]",
    "Prints a draft-07 schema for qa.json, derived from the SAME key tables",
    "config.js validates against — a key the validator refuses cannot appear",
    "in the schema and vice versa (pinned by report-selftest). Point your",
    "editor's JSON schema mapping at this output."
  ].join("\n"),
  changed: [
    "changed — project files changed since the last FULL managed run.",
    "",
    "Usage: node qa/bin/cli.js changed [--json] [--quiet] [--version]",
    "Diffs the current tree (the same scan universe tools see) against the",
    "manifest written by the last full verify (state/file-manifest.json).",
    "The added/removed/changed lists feed `verify --only a,b` loops. Exits 2",
    "before the first full run (no baseline exists). Config or spec edits",
    "are not file changes and are deliberately not reported here."
  ].join("\n"),
  dashboard: [
    "dashboard — serve the harness dashboard (HTTP + SSE).",
    "",
    "Usage: node qa/bin/cli.js dashboard [--host H] [--port P] [--quiet] [--json]",
    "Spawns bin/dashboard-server.js: GET / (the page), /api/plugins,",
    "/api/sequence, /api/runs, POST /api/run, /api/events (SSE). Flags",
    "and endpoints are the server's own: --help lists them."
  ].join("\n"),
  daemon: [
    "daemon — the continuous loop (or one tick with --once).",
    "",
    "Usage: node qa/bin/cli.js daemon [--once] [--quiet] [--json]",
    "Spawns bin/daemon.js: every tick plans, pre-checks, and runs one",
    "full verify pass under a budget, heartbeating and journaling",
    "throughout. Single instance per state location (pidfile-guarded)."
  ].join("\n"),
  version: [
    "version — the harness version.",
    "",
    "Usage: node qa/bin/cli.js version",
    "Prints \"universal-qa-harness <version>\" from qa.json and exits 0."
  ].join("\n"),
  help: [
    "help — this help, or one command's detail.",
    "",
    "Usage: node qa/bin/cli.js help [command]",
    "Every command is a valid topic (init, verify, plan, run, list,",
    "sequence, info, package, diff, report, schema, changed, dashboard,",
    "daemon, version, help)."
  ].join("\n")
};

function usageError(msg) {
  process.stderr.write("qa cli: " + msg + "\n");
  process.stderr.write("Run with --help.\n");
  process.exit(2);
}

function main() {
  var argv = process.argv.slice(2);
  var command = argv[0];
  var rest = argv.slice(1);

  if (!command || command === "help") {
    var topic = rest[0];
    if (topic && COMMAND_HELP[topic]) {
      process.stdout.write(COMMAND_HELP[topic] + "\n");
      process.exit(0);
    }
    if (topic) usageError('unknown help topic "' + topic + '" (topics: ' +
      Object.keys(COMMAND_HELP).sort().join(", ") + ")");
    process.stdout.write(HELP + "\n");
    process.exit(command === "help" ? 0 : 2);
  }

  if (command === "--help" || command === "-h") {
    process.stdout.write(HELP + "\n");
    process.exit(0);
  }
  if (command === "--version" || command === "version") {
    printHarnessVersion();
  }

  /* -- Long-running surfaces: spawn the dedicated bins (passthrough). -- */
  if (command === "dashboard" || command === "daemon") {
    var bin = command === "dashboard" ? "dashboard-server.js" : "daemon.js";
    var binPath = path.join(QA_ROOT, "bin", bin);
    if (!fsx.isFile(binPath)) usageError("missing bin: " + bin);
    var child = require("child_process").spawn(process.execPath, [binPath].concat(rest), {
      stdio: "inherit",
      windowsHide: true
    });
    child.on("error", function (e) {
      process.stderr.write("qa cli: could not start " + bin + ": " + e.message + "\n");
      process.exit(1);
    });
    child.on("close", function (code) {
      process.exit(code === null ? 1 : code);
    });
    return;
  }

  /* -- Inspection + execution commands all go through the harness. -- */
  if (command === "init" || command === "verify" || command === "plan" ||
      command === "sequence" || command === "list" || command === "info" ||
      command === "run" || command === "package" || command === "diff" ||
      command === "report" || command === "schema" || command === "changed") {
    runHarnessCommand(command, rest);
    return;
  }

  usageError('unknown command "' + command + '"');
}

function runHarnessCommand(command, rest) {
  /* Global pre-scan: --project-root is consumed here, ahead of the strict
     per-command parsers (whose specs stay narrow). It accepts both
     "--project-root PATH" and "--project-root=PATH". --quiet/--json are
     only PEEKED at so the root-anchoring notice respects output
     discipline; the flags themselves stay in rest for the real parser. */
  var projectRootArg = null;
  var noticeSilent = false;
  var scanned = [];
  for (var pi = 0; pi < rest.length; pi++) {
    var tok = rest[pi];
    if (tok === "--project-root") {
      if (pi + 1 >= rest.length) usageError('flag "--project-root" needs a value');
      projectRootArg = rest[pi + 1];
      pi++;
    } else if (tok.indexOf("--project-root=") === 0) {
      projectRootArg = tok.slice("--project-root=".length);
    } else {
      if (tok === "--quiet" || tok === "--json") noticeSilent = true;
      scanned.push(tok);
    }
  }
  if (projectRootArg !== null && !projectRootArg.trim()) {
    usageError('flag "--project-root" needs a non-empty value');
  }
  rest = scanned;

  var harness = harnessLib.createHarness({
    qaRoot: QA_ROOT,
    projectRoot: projectRootArg === null ? undefined : projectRootArg,
    onNotice: function (msg) { if (!noticeSilent) process.stderr.write(msg + "\n"); }
  });

  if (command === "init") {
    var iSpecs = { check: "flag", json: "flag", quiet: "flag", help: "flag", version: "flag" };
    var iP = fsx.parseArgs(rest, iSpecs);
    if (iP.errors.length) usageError(iP.errors[0]);
    if (iP.flags.help) {
      process.stdout.write(COMMAND_HELP.init + "\n");
      process.exit(0);
    }
    if (iP.flags.version) printHarnessVersion();
    var iRes = harness.init({ check: !!iP.flags.check, json: !!iP.flags.json, quiet: !!iP.flags.quiet });
    process.exit(iRes.exitCode);
  }

  if (command === "verify" || command === "plan") {
    var vSpecs = {
      fix: "flag", force: "flag", label: "value", only: "value", json: "flag",
      quiet: "flag", plan: "flag", concurrency: "value", help: "flag", version: "flag"
    };
    var vP = fsx.parseArgs(rest, vSpecs);
    if (vP.errors.length) usageError(vP.errors[0]);
    if (vP.flags.help) {
      process.stdout.write(COMMAND_HELP[command] + "\n");
      process.exit(0);
    }
    if (vP.flags.version) printHarnessVersion();
    var only = null;
    if (vP.values.only !== undefined) {
      only = vP.values.only.split(",").map(function (s) { return s.trim(); }).filter(Boolean);
      if (!only.length) only = null;
    }
    var concurrencyArg = null;
    if (vP.values.concurrency !== undefined) {
      var cRaw = vP.values.concurrency.trim();
      if (!/^\d+$/.test(cRaw) || Number(cRaw) < 1) {
        usageError('--concurrency must be an integer >= 1, got: "' + vP.values.concurrency + '"');
      }
      concurrencyArg = Number(cRaw);
    }
    var planOnly = command === "plan" || !!vP.flags.plan;
    var vRes = harness.run({
      label: vP.values.label !== undefined ? vP.values.label : null,
      only: only,
      fix: !!vP.flags.fix,
      force: !!vP.flags.force,
      planOnly: planOnly,
      concurrency: concurrencyArg,
      json: !!vP.flags.json,
      quiet: !!vP.flags.quiet
    });
    process.exit(vRes.exitCode);
  }

  if (command === "sequence") {
    var seqP = fsx.parseArgs(rest, { help: "flag", json: "flag", quiet: "flag", version: "flag" });
    if (seqP.errors.length) usageError(seqP.errors[0]);
    if (seqP.flags.help) {
      process.stdout.write(COMMAND_HELP.sequence + "\n");
      process.exit(0);
    }
    if (seqP.flags.version) printHarnessVersion();
    var prep = harness.prepare(null);
    if (!prep.ok) {
      prep.errors.forEach(function (e) { process.stderr.write("qa cli: " + e + "\n"); });
      process.exit(2);
    }
    if (seqP.flags.json) {
      process.stdout.write(JSON.stringify({
        plan: prep.plan.map(function (p) {
          return { name: p.name, kind: p.kind, priority: p.priority, requires: p.requires };
        }),
        skipped: prep.skipped
      }, null, 2) + "\n");
      process.exit(0);
    }
    if (!seqP.flags.quiet) {
      var lines = ["execution order (managed by harness.js — deterministic):"];
      prep.plan.forEach(function (p, i) {
        lines.push("  " + (i + 1) + ". " + reportLib.pad(p.name, 26) + p.kind +
          " p" + p.priority + (p.requires.length ? "  requires: " + p.requires.join(",") : ""));
      });
      prep.skipped.forEach(function (s) {
        lines.push("  - " + reportLib.pad(s.name, 26) + "skip (" + s.reason + ")");
      });
      process.stdout.write(lines.join("\n") + "\n");
    }
    process.exit(0);
  }

  if (command === "diff") {
    var dSpecs = {
      json: "flag", quiet: "flag", help: "flag", version: "flag",
      cross: "flag", "allow-spec-drift": "flag"
    };
    var dP = fsx.parseArgs(rest, dSpecs);
    if (dP.errors.length) usageError(dP.errors[0]);
    if (dP.flags.help) {
      process.stdout.write(COMMAND_HELP.diff + "\n");
      process.exit(0);
    }
    if (dP.flags.version) printHarnessVersion();
    if (dP.positional.length !== 2) {
      usageError('diff needs exactly two report references (got ' +
        dP.positional.length + '): diff <A> <B>');
    }
    var dPrep = harness.prepare(null);
    if (!dPrep.ok) {
      dPrep.errors.forEach(function (e) { process.stderr.write("qa cli: " + e + "\n"); });
      process.exit(2);
    }
    var reportsDir = path.join(dPrep.locations.state, "reports");
    var refA = diffLib.resolveReportPath(dP.positional[0], reportsDir);
    var refB = diffLib.resolveReportPath(dP.positional[1], reportsDir);
    [refA, refB].forEach(function (r) {
      if (!r.ok) usageError("diff: " + r.error);
    });
    var loadReport = function (ref) {
      var res = configLib.readJsonFile(ref.path);
      if (!res.ok) usageError("diff: cannot read report " + ref.display + ": " + res.error);
      return res.value;
    };
    var reportA = loadReport(refA);
    var reportB = loadReport(refB);
    var guard = diffLib.specGuard(reportA, reportB);
    if (!guard.ok && !dP.flags["allow-spec-drift"]) {
      if (dP.flags.json) {
        process.stdout.write(JSON.stringify(
          { ok: false, exitCode: 2, errors: [guard.reason] }, null, 2) + "\n");
      } else {
        process.stderr.write("qa diff: REFUSED — " + guard.reason + "\n");
      }
      process.exit(2);
    }
    if (dP.flags.cross) {
      var xRes = crossLib.crossDiffReports(reportA, reportB);
      var xtA = diffLib.truncationFlags(reportA);
      var xtB = diffLib.truncationFlags(reportB);
      if (dP.flags.json) {
        process.stdout.write(JSON.stringify({
          cross: true,
          a: { reference: refA.display,
            runId: reportA.harness && reportA.harness.runId || null,
            findingsTruncated: xtA.truncated },
          b: { reference: refB.display,
            runId: reportB.harness && reportB.harness.runId || null,
            findingsTruncated: xtB.truncated },
          specDigest: reportA.harness && reportA.harness.specDigest || null,
          projectOnlyFilter: xRes.projectOnly,
          skippedPlugins: xRes.skippedPlugins,
          sharedPlugins: xRes.sharedPlugins,
          perPlugin: xRes.perPlugin,
          aOnly: xRes.aOnly,
          bOnly: xRes.bOnly,
          counts: xRes.counts,
          exact: xRes.exact,
          specNote: guard.warn || null,
          specDriftAllowed: !guard.ok
        }, null, 2) + "\n");
      } else if (!dP.flags.quiet) {
        var xLines = [
          "cross diff " + refA.display + " <-> " + refB.display +
            " (" + xRes.counts.sharedPlugins + " shared plugin(s), " +
            xRes.counts.aSignatures + "/" + xRes.counts.bSignatures +
            " signature(s))"
        ];
        if (guard.warn) xLines.push("  note: " + guard.warn);
        if (!guard.ok) xLines.push("  note: spec drift allowed by --allow-spec-drift");
        if (xtA.truncated || xtB.truncated) {
          xLines.push("  note: findings were truncated (cap 500) — parity is exact only below the cap");
        }
        if (xRes.skippedPlugins.a.length) {
          xLines.push("  skipped (A-only plugins): " + xRes.skippedPlugins.a.join(", "));
        }
        if (xRes.skippedPlugins.b.length) {
          xLines.push("  skipped (B-only plugins): " + xRes.skippedPlugins.b.join(", "));
        }
        Object.keys(xRes.perPlugin).sort().forEach(function (n) {
          var row = xRes.perPlugin[n];
          xLines.push("  " + (row.exact ? "OK  " : "DIFF") + " " + reportLib.pad(n, 26) +
            row.a + "/" + row.b + " signature(s)" +
            (row.exact ? "" : " — aOnly " + row.aOnly + ", bOnly " + row.bOnly));
        });
        var xCap = 20;
        xRes.aOnly.slice(0, xCap).forEach(function (r) {
          var f = r.finding;
          xLines.push("  A-only " + r.plugin + " " + (f.checkId || f.type || "?") + " " +
            (f.file || "?") + ":" + (f.line || 0));
        });
        xRes.bOnly.slice(0, xCap).forEach(function (r) {
          var f = r.finding;
          xLines.push("  B-only " + r.plugin + " " + (f.checkId || f.type || "?") + " " +
            (f.file || "?") + ":" + (f.line || 0));
        });
        if (xRes.aOnly.length > xCap) {
          xLines.push("  … and " + (xRes.aOnly.length - xCap) + " more A-only");
        }
        if (xRes.bOnly.length > xCap) {
          xLines.push("  … and " + (xRes.bOnly.length - xCap) + " more B-only");
        }
        xLines.push(xRes.exact
          ? "parity EXACT — " + xRes.counts.aSignatures + " signature(s) match on both sides"
          : "parity MISMATCH — " + xRes.counts.aOnly + " A-only, " +
            xRes.counts.bOnly + " B-only");
        process.stdout.write(xLines.join("\n") + "\n");
      }
      process.exit(xRes.exact ? 0 : 1);
    }
    var dRes = diffLib.diffReports(reportA, reportB);
    var truncA = diffLib.truncationFlags(reportA);
    var truncB = diffLib.truncationFlags(reportB);
    if (dP.flags.json) {
      process.stdout.write(JSON.stringify({
        a: { reference: refA.display, label: reportA.harness && reportA.harness.label || null,
          runId: reportA.harness && reportA.harness.runId || null,
          findingsTruncated: truncA.truncated },
        b: { reference: refB.display, label: reportB.harness && reportB.harness.label || null,
          runId: reportB.harness && reportB.harness.runId || null,
          findingsTruncated: truncB.truncated },
        specNote: guard.warn || null,
        specDriftAllowed: !guard.ok,
        added: dRes.added,
        removed: dRes.removed,
        counts: dRes.counts
      }, null, 2) + "\n");
    } else if (!dP.flags.quiet) {
      var dLines = [
        "diff " + refA.display + " -> " + refB.display +
          " (" + dRes.counts.kept + " unchanged, " + dRes.counts.added + " new, " +
          dRes.counts.removed + " resolved)"
      ];
      if (guard.warn) dLines.push("  note: " + guard.warn);
      if (!guard.ok) dLines.push("  note: spec drift allowed by --allow-spec-drift");
      if (truncA.truncated || truncB.truncated) {
        dLines.push("  note: findings were truncated (cap 500) in " +
          [truncA.truncated ? refA.display : null, truncB.truncated ? refB.display : null]
            .filter(Boolean).join(" and ") + " — the diff below the cap is exact only");
      }
      dRes.added.forEach(function (r) {
        var f = r.finding;
        dLines.push("  + " + r.plugin + " " + (f.checkId || f.type || "?") + " " +
          (f.file || "?") + ":" + (f.line || 0) + " " + (f.severity || ""));
      });
      dRes.removed.forEach(function (r) {
        var f = r.finding;
        dLines.push("  - " + r.plugin + " " + (f.checkId || f.type || "?") + " " +
          (f.file || "?") + ":" + (f.line || 0) + " " + (f.severity || ""));
      });
      if (!dRes.added.length && !dRes.removed.length) dLines.push("  (findings identical)");
      process.stdout.write(dLines.join("\n") + "\n");
    }
    /* Exit contract: new findings are regressions — exit 1 so CI gates on
       the diff; resolved-only and identical reports exit 0. */
    process.exit(dRes.added.length > 0 ? 1 : 0);
  }

  if (command === "report") {
    var repSpecs = { html: "flag", json: "flag", quiet: "flag", help: "flag", version: "flag" };
    var repP = fsx.parseArgs(rest, repSpecs);
    if (repP.errors.length) usageError(repP.errors[0]);
    if (repP.flags.help) {
      process.stdout.write(COMMAND_HELP.report + "\n");
      process.exit(0);
    }
    if (repP.flags.version) printHarnessVersion();
    if (repP.positional.length !== 1) {
      usageError("report needs exactly one report reference: report <ref>");
    }
    var repPrep = harness.prepare(null);
    if (!repPrep.ok) {
      repPrep.errors.forEach(function (e) { process.stderr.write("qa cli: " + e + "\n"); });
      process.exit(2);
    }
    var repDir = path.join(repPrep.locations.state, "reports");
    var repRef = diffLib.resolveReportPath(repP.positional[0], repDir);
    if (!repRef.ok) usageError("report: " + repRef.error);
    var repRes = configLib.readJsonFile(repRef.path);
    if (!repRes.ok) usageError("report: cannot read " + repRef.display + ": " + repRes.error);
    if (repP.flags.quiet) process.exit(0);
    if (repP.flags.html) {
      process.stdout.write(htmlLib.renderRunReportHtml(repRes.value) + "\n");
    } else {
      process.stdout.write(JSON.stringify(repRes.value, null, 2) + "\n");
    }
    process.exit(0);
  }

  if (command === "schema") {
    var schP = fsx.parseArgs(rest, { json: "flag", quiet: "flag", help: "flag", version: "flag" });
    if (schP.errors.length) usageError(schP.errors[0]);
    if (schP.flags.help) {
      process.stdout.write(COMMAND_HELP.schema + "\n");
      process.exit(0);
    }
    if (schP.flags.version) printHarnessVersion();
    if (!schP.flags.quiet) {
      process.stdout.write(JSON.stringify(schemaLib.buildMasterSchema(), null, 2) + "\n");
    }
    process.exit(0);
  }

  if (command === "changed") {
    var chP = fsx.parseArgs(rest, { json: "flag", quiet: "flag", help: "flag", version: "flag" });
    if (chP.errors.length) usageError(chP.errors[0]);
    if (chP.flags.help) {
      process.stdout.write(COMMAND_HELP.changed + "\n");
      process.exit(0);
    }
    if (chP.flags.version) printHarnessVersion();
    var chPrep = harness.prepare(null);
    if (!chPrep.ok) {
      chPrep.errors.forEach(function (e) { process.stderr.write("qa cli: " + e + "\n"); });
      process.exit(2);
    }
    var baseline = manifestLib.readManifest(chPrep.locations.state);
    if (!baseline || !baseline.files) {
      process.stderr.write("qa changed: no baseline manifest yet — run a full verify first\n");
      process.exit(2);
    }
    var current = manifestLib.collectManifest(chPrep.projectRoot, chPrep.scan);
    var ch = manifestLib.diffManifests(baseline.files, current);
    if (chP.flags.json) {
      process.stdout.write(JSON.stringify({
        baseline: { runId: baseline.runId || null, takenAt: baseline.takenAt || null },
        added: ch.added,
        removed: ch.removed,
        changed: ch.changed,
        counts: { added: ch.added.length, removed: ch.removed.length, changed: ch.changed.length }
      }, null, 2) + "\n");
    } else if (!chP.flags.quiet) {
      var chLines = ["changed since run " + (baseline.runId || "?") + " (" +
        baseline.takenAt + ") — " + ch.added.length + " added, " +
        ch.removed.length + " removed, " + ch.changed.length + " changed"];
      ch.added.forEach(function (k) { chLines.push("  + " + k); });
      ch.removed.forEach(function (k) { chLines.push("  - " + k); });
      ch.changed.forEach(function (k) { chLines.push("  ~ " + k); });
      if (!ch.added.length && !ch.removed.length && !ch.changed.length) {
        chLines.push("  (tree matches the baseline manifest)");
      }
      process.stdout.write(chLines.join("\n") + "\n");
    }
    process.exit(0);
  }

  if (command === "list") {
    var lSpecs = { json: "flag", quiet: "flag", help: "flag", version: "flag" };
    var lP = fsx.parseArgs(rest, lSpecs);
    if (lP.errors.length) usageError(lP.errors[0]);
    if (lP.flags.help) {
      process.stdout.write(COMMAND_HELP.list + "\n");
      process.exit(0);
    }
    if (lP.flags.version) printHarnessVersion();
    var lPrep = harness.prepare(null);
    if (!lPrep.ok) {
      lPrep.errors.forEach(function (e) { process.stderr.write("qa cli: " + e + "\n"); });
      process.exit(2);
    }
    var wantJson = !!lP.flags.json;
    var scope = rest.filter(function (a) { return a.indexOf("--") !== 0; })[0];
    if (scope && scope !== "tools" && scope !== "tests") {
      usageError('list scope must be "tools" or "tests", got: ' + JSON.stringify(scope));
    }
    var rows = lPrep.configured.slice().sort(function (a, b) {
      return seqLib.comparePlugins(a, b, lPrep.kindOrder);
    }).filter(function (p) {
      return !scope || (scope === "tools" ? p.kind === "tool" : p.kind === "test");
    }).map(function (p) {
      var skipped = lPrep.skipped.some(function (s) { return s.name === p.name; });
      return {
        name: p.name,
        kind: p.kind,
        version: p.mod.version,
        priority: p.priority,
        enabled: p.enabled,
        active: !skipped,
        requires: p.requires,
        description: p.mod.description,
        config: wantJson ? p.config : undefined
      };
    });
    if (wantJson) {
      process.stdout.write(JSON.stringify({ plugins: rows }, null, 2) + "\n");
    } else if (!lP.flags.quiet) {
      var lLines = [reportLib.pad("NAME", 26) + reportLib.pad("KIND", 6) +
        reportLib.pad("VERSION", 9) + reportLib.pad("PRI", 5) +
        reportLib.pad("STATE", 8) + "DESCRIPTION"];
      rows.forEach(function (r) {
        lLines.push(reportLib.pad(r.name, 26) + reportLib.pad(r.kind, 6) +
          reportLib.pad(r.version, 9) + reportLib.pad(String(r.priority), 5) +
          reportLib.pad(r.active ? "active" : "skip", 8) + r.description);
      });
      process.stdout.write(lLines.join("\n") + "\n");
    }
    process.exit(0);
  }

  if (command === "info" || command === "run" || command === "package") {
    /* Resolve the target plugin from a prepare() pass. `--help` with no
       target prints the command's own help (the convention every command
       surface honors); with a target it becomes the plugin's help below. */
    var target = command === "package" ? "deployment-packager" :
      (rest[0] && rest[0].indexOf("--") !== 0 ? rest[0] : null);
    var flagArgs = command === "package" ? rest : rest.slice(1);
    var bareHelp = !target && rest.indexOf("--help") !== -1;
    if (bareHelp && COMMAND_HELP[command]) {
      process.stdout.write(COMMAND_HELP[command] + "\n");
      process.exit(0);
    }
    if (!target) usageError(command + " needs a plugin name" +
      (command === "package" ? "" : " (see: qa/bin/cli.js list)"));
    var rPrep = harness.prepare(null);
    if (!rPrep.ok) {
      rPrep.errors.forEach(function (e) { process.stderr.write("qa cli: " + e + "\n"); });
      process.exit(2);
    }
    var found = null;
    rPrep.configured.forEach(function (p) {
      if (p.name === target) found = p;
    });
    if (!found) {
      var names = rPrep.configured.map(function (p) { return p.name; }).sort().join(", ");
      usageError('unknown plugin "' + target + '" (discovered: ' + names + ")");
    }

    var specs = cliLib.pluginSpecs(found.mod);
    var parsed = fsx.parseArgs(flagArgs, specs);
    if (parsed.errors.length) {
      parsed.errors.forEach(function (e) { process.stderr.write(found.name + ": " + e + "\n"); });
      process.stderr.write("Run with --help.\n");
      process.exit(2);
    }
    if (parsed.flags.help) {
      process.stdout.write(cliLib.renderPluginHelp(found.mod, QA_ROOT) + "\n");
      process.exit(0);
    }
    if (parsed.flags.version) {
      /* The same line the standalone entry prints for this plugin. */
      process.stdout.write(found.name + " " + found.mod.version +
        " (harness " + cliLib.harnessVersion(QA_ROOT) + ")\n");
      process.exit(0);
    }
    if (command === "info") {
      if (parsed.flags.json) {
        process.stdout.write(JSON.stringify({
          name: found.name,
          kind: found.kind,
          version: found.mod.version,
          description: found.mod.description,
          requires: found.requires,
          provides: found.mod.provides || [],
          enabled: found.enabled,
          priority: found.priority,
          cli: found.mod.cli || { options: [] },
          config: found.config,
          dir: found.dir
        }, null, 2) + "\n");
      } else {
        var iLines = [
          found.name + " — " + found.mod.description,
          "kind: " + found.kind + " · version: " + found.mod.version +
            " · priority: " + found.priority + " · enabled: " + found.enabled,
          "requires: " + (found.requires.length ? found.requires.join(", ") : "(none)"),
          "",
          "merged configuration (defaults + qa.json):",
          JSON.stringify(found.config, null, 2),
          "",
          cliLib.renderPluginHelp(found.mod, null)
        ];
        process.stdout.write(iLines.join("\n") + "\n");
      }
      process.exit(0);
    }

    /* run / package: parse option flags into third-layer overrides. */
    var ovRes = cliLib.buildOverride(found.mod, parsed);
    if (!ovRes.ok) {
      ovRes.errors.forEach(function (e) { process.stderr.write(found.name + ": " + e + "\n"); });
      process.exit(2);
    }
    var overrides = {};
    overrides[found.name] = (function (o) {
      var out = {};
      Object.keys(o).forEach(function (k) { out[k] = o[k]; });
      out.enabled = true; /* explicit invocation is intent — even for a
                             by-default-disabled operator tool */
      return out;
    })(ovRes.override);
    /* The execution instance must inherit the SAME root anchoring as the
       planning instance — a second harness without projectRoot would
       re-climb and scan the wrong tree. */
    var runHarness = harnessLib.createHarness({
      qaRoot: QA_ROOT,
      projectRoot: projectRootArg === null ? undefined : projectRootArg,
      configOverrides: overrides,
      onNotice: function (msg) { if (!noticeSilent) process.stderr.write(msg + "\n"); }
    });
    var rRes = runHarness.run({
      label: parsed.values.label !== undefined ? parsed.values.label : ("cli:" + found.name),
      only: [found.name],
      fix: !!parsed.flags.fix,
      json: !!parsed.flags.json,
      quiet: !!parsed.flags.quiet
    });
    process.exit(rRes.exitCode);
  }
}

main();
