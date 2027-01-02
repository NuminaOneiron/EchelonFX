"use strict";
/*
 * qa/plugins/_helpers/command-plugin.js
 * Shared adapter for command-backed QA plugins.
 *
 * The harness owns plugin discovery, dependency ordering, lifecycle, result
 * validation and reporting. This adapter only maps a bounded list of argv-
 * based commands onto the existing test-runner subprocess implementation.
 * Commands never pass through a shell.
 */

var fs = require("fs");
var path = require("path");
var os = require("os");
var runner = require("../tools/test-runner/lib.js");

var MAX_COMMANDS = 64;
var MAX_TIMEOUT_MS = 24 * 60 * 60 * 1000;
var SUITE_KEYS = [
  "name", "entry", "engine", "prefixArgs", "args", "timeoutMs", "bunTest", "platforms", "outputFile", "direct"
];
var KNOWN_PLATFORMS = ["linux", "win32", "darwin"];

function isPlainObject(value) {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function validateStringArray(value, label, errors) {
  if (value === undefined) return;
  if (!Array.isArray(value)) {
    errors.push(label + " must be an array of strings");
    return;
  }
  value.forEach(function (item, index) {
    if (typeof item !== "string" || item.indexOf("\0") !== -1) {
      errors.push(label + "[" + index + "] must be a string without NUL bytes");
    }
  });
}

function validateSuite(suite, label) {
  var errors = [];
  var where = label || "command";
  if (!isPlainObject(suite)) {
    return { ok: false, errors: [where + " must be an object"] };
  }

  if (typeof suite.name !== "string" || !suite.name.trim()) {
    errors.push(where + ".name must be a non-empty string");
  }
  if (typeof suite.entry !== "string" || !suite.entry.trim()) {
    errors.push(where + ".entry must be a non-empty path");
  } else if (suite.entry.indexOf("\0") !== -1) {
    errors.push(where + ".entry must not contain NUL bytes");
  }
  if (suite.engine !== undefined &&
      (typeof suite.engine !== "string" || !suite.engine.trim() || suite.engine.indexOf("\0") !== -1)) {
    errors.push(where + ".engine must be a non-empty executable name or path");
  }
  validateStringArray(suite.prefixArgs, where + ".prefixArgs", errors);
  validateStringArray(suite.args, where + ".args", errors);

  if (suite.timeoutMs !== undefined &&
      (!Number.isSafeInteger(suite.timeoutMs) || suite.timeoutMs < 1 || suite.timeoutMs > MAX_TIMEOUT_MS)) {
    errors.push(where + ".timeoutMs must be an integer from 1 through " + MAX_TIMEOUT_MS);
  }
  if (suite.bunTest !== undefined && typeof suite.bunTest !== "boolean") {
    errors.push(where + ".bunTest must be a boolean");
  }
  if (suite.direct !== undefined && typeof suite.direct !== "boolean") {
    errors.push(where + ".direct must be a boolean");
  }
  if (suite.direct === true && suite.engine !== undefined) {
    errors.push(where + ".engine must be omitted when direct execution is enabled");
  }
  if (suite.outputFile !== undefined) {
    var outputPath = suite.outputFile;
    var segments = typeof outputPath === "string" ? outputPath.split("/") : [];
    if (typeof outputPath !== "string" || !outputPath.trim() ||
        path.isAbsolute(outputPath) || /^[A-Za-z]:/.test(outputPath) ||
        outputPath.indexOf("\\") !== -1 || outputPath.indexOf("\0") !== -1 ||
        segments.some(function (part) { return !part || part === "." || part === ".."; })) {
      errors.push(where + ".outputFile must be a safe project-relative path using forward slashes");
    }
  }
  if (suite.platforms !== undefined) {
    if (!Array.isArray(suite.platforms) || suite.platforms.length === 0) {
      errors.push(where + ".platforms must be a non-empty array");
    } else {
      var seenPlatforms = {};
      suite.platforms.forEach(function (platform) {
        if (KNOWN_PLATFORMS.indexOf(platform) === -1) {
          errors.push(where + ".platforms contains unsupported platform " + JSON.stringify(platform));
        } else if (seenPlatforms[platform]) {
          errors.push(where + ".platforms contains duplicate platform " + JSON.stringify(platform));
        } else {
          seenPlatforms[platform] = true;
        }
      });
    }
  }

  Object.keys(suite).forEach(function (key) {
    if (SUITE_KEYS.indexOf(key) === -1) {
      errors.push(where + " has unsupported key " + JSON.stringify(key));
    }
  });
  return { ok: errors.length === 0, errors: errors };
}

function validateConfig(config, kind) {
  var errors = [];
  if (!isPlainObject(config)) {
    return { ok: false, errors: ["plugin config must be an object"] };
  }

  if (kind === "test") {
    var result = validateSuite(config.suite, "config.suite");
    if (!result.ok) errors = errors.concat(result.errors);
    Object.keys(config).forEach(function (key) {
      if (key !== "suite") errors.push("test plugin config has unsupported key " + JSON.stringify(key));
    });
  } else {
    var commands = config.commands === undefined ? [] : config.commands;
    if (!Array.isArray(commands)) {
      errors.push("config.commands must be an array");
    } else {
      if (commands.length > MAX_COMMANDS) {
        errors.push("config.commands may contain at most " + MAX_COMMANDS + " commands");
      }
      commands.forEach(function (command, index) {
        var result = validateSuite(command, "config.commands[" + index + "]");
        if (!result.ok) errors = errors.concat(result.errors);
      });
    }
    Object.keys(config).forEach(function (key) {
      if (key !== "commands") errors.push("tool plugin config has unsupported key " + JSON.stringify(key));
    });
  }

  return { ok: errors.length === 0, errors: errors };
}

function selfTest() {
  var valid = {
    name: "valid-command",
    entry: "scripts/check.js",
    engine: "node",
    prefixArgs: ["--experimental-strip-types"],
    args: ["--json"],
    timeoutMs: 1000,
    bunTest: false,
    platforms: ["linux", "win32"]
  };
  var cases = [
    validateSuite(valid, "valid").ok,
    !validateSuite(null, "null").ok,
    !validateSuite({ name: "missing-entry" }, "missing-entry").ok,
    !validateSuite({ name: "bad-args", entry: "check.js", args: "--json" }, "bad-args").ok,
    !validateSuite({ name: "bad-timeout", entry: "check.js", timeoutMs: 0 }, "bad-timeout").ok,
    !validateSuite({ name: "fractional-timeout", entry: "check.js", timeoutMs: 1.5 }, "fractional-timeout").ok,
    validateConfig({ suite: valid }, "test").ok,
    !validateConfig({}, "test").ok,
    validateConfig({ commands: [valid] }, "tool").ok,
    !validateConfig({ commands: [valid, null] }, "tool").ok,
    !validateConfig({ commands: [] , unexpected: true }, "tool").ok,
    !validateSuite({ name: "nul-entry", entry: "bad\0path" }, "nul-entry").ok,
    validateSuite({ name: "linux-only", entry: "check.sh", platforms: ["linux"] }, "linux-only").ok,
    !validateSuite({ name: "bad-platform", entry: "check.sh", platforms: ["win" ] }, "bad-platform").ok,
    !validateSuite({ name: "empty-platforms", entry: "check.sh", platforms: [] }, "empty-platforms").ok,
    validateSuite({ name: "json-report", entry: "report.py", outputFile: "qa/reports/report.json" }, "json-report").ok,
    !validateSuite(
      { name: "absolute-report", entry: "report.py", outputFile: path.join(os.tmpdir(), "report.json") },
      "absolute-report"
    ).ok,
    !validateSuite({ name: "parent-report", entry: "report.py", outputFile: "../report.json" }, "parent-report").ok,
    !validateSuite(
      { name: "windows-report", entry: "report.py", outputFile: "qa\\reports\\report.json" },
      "windows-report"
    ).ok,
    validateSuite({
      name: "direct-native", entry: "tool.exe", direct: true, args: ["--self-test"]
    }, "direct-native").ok,
    !validateSuite({
      name: "ambiguous-native", entry: "tool.exe", direct: true, engine: "node"
    }, "ambiguous-native").ok
  ];

  /* Exercise the actual subprocess -> captured stdout -> safe report file path.
     A real child process is used instead of a mocked runner so this test also
     covers the platform-specific spawn/argument handling in test-runner. */
  var captureWorked = false;
  var tempRoot = null;
  try {
    tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "qa-command-plugin-"));
    fs.writeFileSync(
      path.join(tempRoot, "emit-report.js"),
      'process.stdout.write("{\\"schemaVersion\\":1,\\"ok\\":true}");\n',
      "utf8"
    );
    var capturePlugin = create({
      name: "command-output-capture-selftest",
      kind: "tool",
      description: "temporary adapter self-test"
    });
    var captureResult = capturePlugin.run({
      config: {
        commands: [{
          name: "emit deterministic JSON report",
          entry: "emit-report.js",
          engine: process.execPath,
          args: [],
          bunTest: false,
          timeoutMs: 10000,
          outputFile: "reports/capture-selftest.json"
        }]
      },
      paths: { projectRoot: tempRoot }
    });
    var captured = fs.readFileSync(
      path.join(tempRoot, "reports", "capture-selftest.json"),
      "utf8"
    );
    captureWorked = captureResult.status === "pass" &&
      captured === '{"schemaVersion":1,"ok":true}';

    fs.writeFileSync(
      path.join(tempRoot, "emit-error.js"),
      [
        'process.stderr.write("Error: deliberate diagnostic fixture");',
        "process.exitCode = 7;"
      ].join("\n"),
      "utf8"
    );
    var diagnosticPlugin = create({
      name: "command-diagnostic-selftest",
      kind: "tool",
      description: "temporary adapter diagnostic self-test"
    });
    var diagnosticResult = diagnosticPlugin.run({
      config: {
        commands: [{
          name: "emit deliberate diagnostic",
          entry: "emit-error.js",
          engine: process.execPath,
          args: [],
          bunTest: false,
          timeoutMs: 10000
        }]
      },
      paths: { projectRoot: tempRoot }
    });
    var diagnosticWorked = diagnosticResult.status === "fail" &&
      diagnosticResult.summary.indexOf("Error: deliberate diagnostic fixture") !== -1;

    var directPlugin = create({
      name: "command-direct-execution-selftest",
      kind: "tool",
      description: "temporary direct-executable adapter self-test"
    });
    var directResult = directPlugin.run({
      config: {
        commands: [{
          name: "run executable without script-path injection",
          entry: process.execPath,
          direct: true,
          args: ["-e", 'process.stdout.write("direct-mode-ok")'],
          timeoutMs: 10000,
          outputFile: "reports/direct-mode.txt"
        }]
      },
      paths: { projectRoot: tempRoot }
    });
    var directOutput = fs.readFileSync(
      path.join(tempRoot, "reports", "direct-mode.txt"),
      "utf8"
    );
    var directWorked = directResult.status === "pass" &&
      directOutput === "direct-mode-ok";
    captureWorked = captureWorked && diagnosticWorked && directWorked;
  } catch (error) {
    captureWorked = false;
  } finally {
    if (tempRoot) fs.rmSync(tempRoot, { recursive: true, force: true });
  }
  cases.push(captureWorked);
  var failures = cases.filter(function (passed) { return !passed; }).length;
  return { checks: cases.length, failures: failures };
}

function create(spec) {
  if (!isPlainObject(spec) || typeof spec.name !== "string" || !spec.name.trim() ||
      typeof spec.description !== "string" || !spec.description.trim()) {
    throw new Error("command-plugin requires a non-empty name and description");
  }
  if (spec.kind !== "tool" && spec.kind !== "test") {
    throw new Error("command-plugin kind must be tool or test");
  }
  if (spec.requires !== undefined &&
      (!Array.isArray(spec.requires) || spec.requires.some(function (value) { return typeof value !== "string"; }))) {
    throw new Error("command-plugin requires must be an array of plugin names");
  }
  if (spec.provides !== undefined &&
      (!Array.isArray(spec.provides) || spec.provides.some(function (value) { return typeof value !== "string"; }))) {
    throw new Error("command-plugin provides must be an array of service names");
  }

  return {
    name: spec.name,
    kind: spec.kind,
    version: spec.version || "1.0.0",
    description: spec.description,
    requires: spec.requires || [],
    provides: spec.provides || (spec.kind === "tool" ? [spec.name] : []),

    init: function (ctx) {
      var result = validateConfig(ctx.config || {}, spec.kind);
      if (!result.ok) {
        throw new Error(spec.name + ": invalid command configuration: " + result.errors.join("; "));
      }
      return {};
    },

    run: function (ctx) {
      var config = ctx.config || {};
      var configuredCommands = spec.kind === "test" ? [config.suite] : (config.commands || []);
      if (!configuredCommands.length) {
        return {
          status: "skip",
          summary: spec.kind === "test" ? "test command is not configured" : "no commands configured",
          metrics: { commands: 0, skipped: 0, durationMs: 0 }
        };
      }
      var commands = configuredCommands.filter(function (command) {
        return !command.platforms || command.platforms.indexOf(process.platform) !== -1;
      });
      var platformSkipped = configuredCommands.length - commands.length;
      if (!commands.length) {
        return {
          status: "skip",
          summary: configuredCommands.length + " command(s) not applicable on " + process.platform,
          metrics: { commands: 0, skipped: platformSkipped, durationMs: 0 }
        };
      }

      var startedAt = Date.now();
      var result = runner.runSuites({
        suites: commands,
        projectRoot: ctx.paths.projectRoot,
        engine: config.engine
      });
      var outputFiles = [];
      var outputErrors = [];
      result.results.forEach(function (item, index) {
        var outputFile = commands[index].outputFile;
        if (!outputFile) return;
        try {
          var outputPath = path.resolve(ctx.paths.projectRoot, outputFile);
          var relativePath = path.relative(ctx.paths.projectRoot, outputPath);
          if (!relativePath || relativePath === ".." ||
              relativePath.indexOf(".." + path.sep) === 0 || path.isAbsolute(relativePath)) {
            throw new Error("output path escapes the project root");
          }
          if (typeof item.capturedStdout !== "string") {
            throw new Error("command runner did not return captured standard output");
          }
          fs.mkdirSync(path.dirname(outputPath), { recursive: true });
          fs.writeFileSync(outputPath, item.capturedStdout, "utf8");
          outputFiles.push(outputFile);
          delete item.capturedStdout;
        } catch (error) {
          item.status = "error";
          item.summary = "report output failed: " + error.message;
          outputErrors.push(item.name + ": " + item.summary);
        }
      });
      var counts = { pass: 0, fail: 0, timeout: 0, error: 0 };
      result.results.forEach(function (item) {
        if (counts[item.status] !== undefined) counts[item.status]++;
      });
      var failures = result.results.filter(function (item) { return item.status !== "pass"; });
      var durationMs = result.results.reduce(function (total, item) {
        return total + (Number.isFinite(item.durationMs) ? item.durationMs : 0);
      }, 0);
      var details = (failures.length ? failures : result.results).slice(0, 3).map(function (item) {
        var detail = item.name + ": " + item.status + " (" + item.summary + ")";
        if (item.status !== "pass") {
          var diagnostic = [
            item.stderrHead, item.stdoutHead, item.stderrTail, item.stdoutTail
          ].filter(Boolean).join("\n");
          if (diagnostic) {
            var diagnosticLines = diagnostic.trim().split("\n");
            var primary = diagnosticLines.filter(function (line) {
              return /(?:Error:|error:|fatal:|manifest mismatch|not found|usage:|fail(?:ed|ure)?)/i.test(line);
            }).slice(-2);
            var tail = diagnosticLines.slice(-2);
            var selected = primary.concat(tail).filter(function (line, index, all) {
              return line.trim() && all.indexOf(line) === index;
            }).slice(-4);
            detail += " — " + selected.join(" | ");
          }
        }
        return detail;
      }).join("; ");
      var summary = result.results.length + " command(s): " + counts.pass +
        " passed, " + failures.length + " failed, " + durationMs + "ms command time" +
        (platformSkipped ? ", " + platformSkipped + " platform skip(s)" : "") +
        (outputFiles.length ? ", " + outputFiles.length + " report file(s)" : "") +
        (details ? " — " + details : "");
      if (summary.length > 400) summary = summary.slice(0, 397) + "…";

      return {
        status: failures.length ? "fail" : "pass",
        summary: summary,
        metrics: {
          commands: result.results.length,
          skipped: platformSkipped,
          passed: counts.pass,
          failed: counts.fail,
          timedOut: counts.timeout,
          errored: counts.error,
          reportFiles: outputFiles.length,
          reportWriteErrors: outputErrors.length,
          durationMs: durationMs,
          elapsedMs: Date.now() - startedAt
        }
      };
    }
  };
}

module.exports = {
  create: create,
  selfTest: selfTest
};
