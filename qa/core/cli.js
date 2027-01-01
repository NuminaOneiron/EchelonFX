"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/cli.js — the CLI belt: one standard surface for every entry point.

   The harness has two CLI shapes, and both parse, help, and override through
   this one module so they can never drift:

   1. The main entry (bin/cli.js) — dispatches commands (list, info, run,
      init, verify, plan, sequence, ...) straight into core/harness.js.
   2. Every plugin as a standalone CLI — plugin.js tails call standalone():
      `node qa/plugins/tools/<name>/plugin.js --help` works for every tool
      and test, because a plugin IS a CLI (its manifest carries its option
      surface as data, validated by the contract).

   Conventions (enforced for
   every surface): --help and --version exit 0 with usage text; unknown
   flags exit 2; --json switches to machine-readable output; --quiet is
   exit-code-only. Option flags override plugin config (layering: shipped
   defaults < qa.json tailoring < CLI flags — an explicit flag always wins).

   Cross-platform: no shellouts anywhere; paths via path.join; identical
   behavior on Linux and Windows.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("./services.js");
var configLib = require("./config.js");
var harnessLib = require("./harness.js");

/* Standard flags every CLI surface accepts (reserved — plugin options may
   never shadow them; the contract rejects collisions at load time). */
var STANDARD_SPECS = {
  help: "flag",
  version: "flag",
  json: "flag",
  quiet: "flag",
  label: "value",
  fix: "flag"
};

/* qaRoot for a plugin directory: the nearest ancestor carrying qa.json
   (works for the shipped layout and for relocated discovery roots). The
   walk runs to the filesystem root — deeply nested deployment trees still
   resolve, and a stray plugin outside any harness fails loudly. */
function findQaRoot(fromDir) {
  var dir = path.resolve(fromDir);
  for (;;) {
    if (fsx.isFile(path.join(dir, "qa.json"))) return dir;
    var parent = path.dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }
  return null;
}

/* Argument specs for one plugin's standalone surface: the standard flags
   plus every declared option (flag | value | array). */
function pluginSpecs(manifest) {
  var specs = {};
  Object.keys(STANDARD_SPECS).forEach(function (k) { specs[k] = STANDARD_SPECS[k]; });
  var opts = (manifest && manifest.cli && manifest.cli.options) || [];
  opts.forEach(function (o) {
    specs[o.name] = o.type === "flag" ? "flag" : "value";
  });
  return specs;
}

/* Coerce one raw CLI string per the option's declared type + parse. A flag
   assigns true unless it declares an explicit boolean value (negation
   flags carry value: false — "--no-x" sets config x to false). */
function coerceOption(raw, option) {
  if (option.type === "flag") return option.value === undefined ? true : option.value;
  var v = raw;
  if (option.parse === "int" || option.parse === "number") {
    v = option.parse === "int" ? parseInt(raw, 10) : parseFloat(raw);
    if (!isFinite(v)) {
      throw new Error("flag --" + option.name + " expects " +
        (option.parse === "int" ? "an integer" : "a number") + ", got: " + JSON.stringify(raw));
    }
    if (option.parse === "int" && Math.floor(v) !== v) {
      throw new Error("flag --" + option.name + " expects an integer, got: " + JSON.stringify(raw));
    }
  }
  if (option.type === "array") {
    v = String(raw).split(",").map(function (s) { return s.trim(); }).filter(Boolean);
  }
  return v;
}

/* Build the {enabled?, config?} override for one plugin from parsed args.
   Targets are dot paths into the plugin config ("severities.E3" style);
   nested objects are created as needed and merged with deepMerge grammar. */
function buildOverride(manifest, parsed) {
  var opts = (manifest && manifest.cli && manifest.cli.options) || [];
  var config = null;
  var errors = [];
  opts.forEach(function (o) {
    var hit = o.type === "flag" ? parsed.flags[o.name] : parsed.values[o.name];
    if (hit === undefined || hit === false) return;
    var value;
    try {
      value = coerceOption(hit, o);
    } catch (e) {
      errors.push(e.message);
      return;
    }
    config = config || {};
    var target = o.target || o.name;
    var segs = target.split(".");
    var cursor = config;
    for (var i = 0; i < segs.length - 1; i++) {
      if (!configLib.isPlainObject(cursor[segs[i]])) cursor[segs[i]] = {};
      cursor = cursor[segs[i]];
    }
    cursor[segs[segs.length - 1]] = value;
  });
  if (errors.length) return { ok: false, errors: errors };
  return { ok: true, override: config ? { config: config } : {} };
}

/* Usage text for one plugin: standard flags + declared options with their
   config targets, plus both invocation shapes (main CLI + standalone). */
function renderPluginHelp(manifest, qaRoot) {
  var lines = [];
  lines.push(manifest.name + " — " + manifest.description);
  lines.push("");
  lines.push("Usage:");
  lines.push("  node qa/bin/cli.js run " + manifest.name + " [flags]");
  lines.push("  node <project>/qa/plugins/" + (manifest.kind === "test" ? "tests" : "tools") +
    "/" + manifest.name + "/plugin.js [flags]   (standalone)");
  lines.push("");
  if (manifest.cli && manifest.cli.usage) {
    lines.push(manifest.cli.usage);
    lines.push("");
  }
  lines.push("Standard flags:");
  lines.push("  --help           this text");
  lines.push("  --version        plugin version");
  lines.push("  --json           machine-readable run report");
  lines.push("  --quiet          exit code only");
  lines.push("  --label NAME     attach a label to the run report");
  lines.push("  --fix            harness fix mode (tools that write opt in)");
  if (manifest.requires && manifest.requires.length) {
    lines.push("");
    lines.push("Requires (pulled in automatically): " + manifest.requires.join(", "));
  }
  var opts = (manifest.cli && manifest.cli.options) || [];
  if (opts.length) {
    lines.push("");
    lines.push("Options (override config; layering: defaults < qa.json < flags):");
    opts.forEach(function (o) {
      var head = "  --" + o.name + (o.type === "flag" ? "" : " <" +
        (o.type === "array" ? "a,b,…" : (o.parse === "int" || o.parse === "number" ? "n" : "value")) + ">");
      /* Pad short heads to the 26-column; a head at or past the column
         keeps at least one space — a long flag name never glues onto its
         description. */
      if (head.length < 26) {
        while (head.length < 26) head += " ";
      } else {
        head += " ";
      }
      lines.push(head + o.description + "  [config: " + (o.target || o.name) + "]");
    });
  }
  if (qaRoot) lines.push("");
  if (qaRoot) lines.push("Harness: " + qaRoot);
  return lines.join("\n");
}

function harnessVersion(qaRoot) {
  var res = fsx.readJsonTolerant(path.join(qaRoot, "qa.json"));
  if (res.ok && res.value && res.value.harness && res.value.harness.version) {
    return res.value.harness.version;
  }
  return "0.0.0";
}

/* Standalone plugin entry — the tail every plugin.js carries:
     if (require.main === module) {
       require(<the belt, three levels up>).standalone(module.exports, __dirname);
     }
   Parses the plugin's own surface, applies flag overrides as the third
   config layer, and runs the plugin (its requirements come along) through
   the harness. Explicit direct invocation force-enables a disabled plugin:
   running a plugin by path IS the intent. */
function standalone(manifest, pluginDir, argv) {
  var args = argv || process.argv.slice(2);
  var qaRoot = findQaRoot(pluginDir);
  if (!qaRoot) {
    process.stderr.write(manifest.name + ": no qa.json found above " + pluginDir +
      " — this plugin is not inside a harness deployment\n");
    process.exit(2);
  }
  var specs = pluginSpecs(manifest);
  var parsed = fsx.parseArgs(args, specs);
  if (parsed.errors.length) {
    parsed.errors.forEach(function (e) { process.stderr.write(manifest.name + ": " + e + "\n"); });
    process.stderr.write("Run with --help.\n");
    process.exit(2);
  }
  if (parsed.flags.help) {
    process.stdout.write(renderPluginHelp(manifest, qaRoot) + "\n");
    process.exit(0);
  }
  if (parsed.flags.version) {
    process.stdout.write(manifest.name + " " + manifest.version +
      " (harness " + harnessVersion(qaRoot) + ")\n");
    process.exit(0);
  }
  var ovRes = buildOverride(manifest, parsed);
  if (!ovRes.ok) {
    ovRes.errors.forEach(function (e) { process.stderr.write(manifest.name + ": " + e + "\n"); });
    process.exit(2);
  }
  var overrides = {};
  overrides[manifest.name] = mergeEnable(ovRes.override, true);
  var harness = harnessLib.createHarness({ qaRoot: qaRoot, configOverrides: overrides });
  var res = harness.run({
    label: parsed.values.label !== undefined ? parsed.values.label : ("cli:" + manifest.name),
    only: [manifest.name],
    fix: !!parsed.flags.fix,
    json: !!parsed.flags.json,
    quiet: !!parsed.flags.quiet
  });
  process.exit(res.exitCode);
}

/* Direct invocation force-enables: {config: ...} + {enabled: true}. */
function mergeEnable(override, enabled) {
  var out = {};
  Object.keys(override).forEach(function (k) { out[k] = override[k]; });
  out.enabled = enabled;
  return out;
}

module.exports = {
  pluginSpecs: pluginSpecs,
  buildOverride: buildOverride,
  renderPluginHelp: renderPluginHelp,
  harnessVersion: harnessVersion,
  standalone: standalone
};
