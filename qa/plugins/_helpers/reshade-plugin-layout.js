"use strict";
/*
 * qa/plugins/_helpers/reshade-plugin-layout.js
 * Repository-layout contract for the ReShade tool and test plugin migration.
 */
var fs = require("fs");
var path = require("path");

var TOOL_PLUGINS = [
  "reshade-shader-harness",
  "reshade-source-audits",
  "reshade-compiler-analysis",
  "reshade-gpu-validation",
  "reshade-performance-analysis",
  "reshade-visual-regression",
  "reshade-asset-pipeline"
];
var TEST_PLUGINS = [
  "reshade-plugin-layout-selftest",
  "reshade-plugin-layout-integrity",
  "reshade-command-adapter-selftest",
  "qa-harness-init-check",
  "reshade-harness-selftest",
  "echelonfx-ui-contract-selftest",
  "echelonfx-source-validator-selftest",
  "echelonfx-lighting-family-selftest",
  "echelonfx-cinematic-family-selftest",
  "echelonfx-color-family-selftest",
  "echelonfx-detail-family-selftest",
  "echelonfx-reconstruction-family-selftest",
  "echelonfx-effects-requirements-selftest",
  "echelonfx-adaptive-sampling-selftest",
  "echelonfx-resource-audit-selftest",
  "echelonfx-presentation-validator-selftest",
  "echelonfx-golden-refresh-selftest"
];

function validDescriptor(descriptor, expectedName, expectedKind) {
  return !!descriptor &&
    descriptor.name === expectedName &&
    descriptor.kind === expectedKind &&
    typeof descriptor.version === "string" &&
    /^\d+\.\d+\.\d+$/.test(descriptor.version) &&
    typeof descriptor.description === "string" &&
    descriptor.description.length > 0;
}

function selfTest() {
  var cases = [
    validDescriptor(
      { name: "example-tool", kind: "tool", version: "1.0.0", description: "valid" },
      "example-tool",
      "tool"
    ),
    validDescriptor(
      { name: "example-test", kind: "test", version: "2.3.4", description: "valid" },
      "example-test",
      "test"
    ),
    !validDescriptor(
      { name: "wrong-name", kind: "tool", version: "1.0.0", description: "bad" },
      "example-tool",
      "tool"
    ),
    !validDescriptor(
      { name: "example-tool", kind: "test", version: "1.0.0", description: "bad kind" },
      "example-tool",
      "tool"
    ),
    !validDescriptor(
      { name: "example-tool", kind: "tool", version: "latest", description: "bad version" },
      "example-tool",
      "tool"
    ),
    !validDescriptor(
      { name: "example-tool", kind: "tool", version: "1.0.0", description: "" },
      "example-tool",
      "tool"
    )
  ];
  var failures = cases.filter(function (ok) { return !ok; }).length;
  return { checks: cases.length, failures: failures };
}

function verifyPluginFolder(qaRoot, kind, name, errors) {
  var base = path.join(qaRoot, "plugins", kind === "tool" ? "tools" : "tests", name);
  var pluginPath = path.join(base, "plugin.js");
  var configPath = path.join(base, "config.json");
  if (!fs.existsSync(pluginPath)) {
    errors.push("missing plugin entry: " + path.relative(qaRoot, pluginPath));
    return;
  }
  if (!fs.existsSync(configPath)) {
    errors.push("missing plugin config: " + path.relative(qaRoot, configPath));
    return;
  }
  var source = fs.readFileSync(pluginPath, "utf8");
  var namePattern = new RegExp('name\\s*:\\s*["\\x27]' + name + '["\\x27]');
  var kindPattern = new RegExp('kind\\s*:\\s*["\\x27]' + kind + '["\\x27]');
  if (!namePattern.test(source)) errors.push(name + ": plugin name does not match its directory");
  if (!kindPattern.test(source)) errors.push(name + ": plugin kind must be " + kind);
  try {
    var config = JSON.parse(fs.readFileSync(configPath, "utf8"));
    if (typeof config.enabled !== "boolean") errors.push(name + ": config.enabled must be boolean");
    if (kind === "test" && config.enabled !== true) errors.push(name + ": migrated test plugins must be enabled");
    if (typeof config.priority !== "number" || config.priority < 1) {
      errors.push(name + ": config.priority must be positive");
    }
  } catch (error) {
    errors.push(name + ": invalid config.json (" + error.message + ")");
  }
}

function verify(projectRoot) {
  var root = path.resolve(projectRoot);
  var qaRoot = path.join(root, "qa");
  var errors = [];
  var qaJson;
  try {
    qaJson = JSON.parse(fs.readFileSync(path.join(qaRoot, "qa.json"), "utf8"));
  } catch (error) {
    return { checks: 0, errors: ["cannot read qa/qa.json: " + error.message] };
  }

  TOOL_PLUGINS.forEach(function (name) { verifyPluginFolder(qaRoot, "tool", name, errors); });
  TEST_PLUGINS.forEach(function (name) { verifyPluginFolder(qaRoot, "test", name, errors); });

  if (fs.existsSync(path.join(qaRoot, "integrations", "reshade"))) {
    errors.push("legacy qa/integrations/reshade directory still exists");
  }
  if (fs.existsSync(path.join(root, "Harness"))) {
    errors.push("legacy top-level Harness directory still exists");
  }
  var discovery = qaJson.plugins && qaJson.plugins.discovery || [];
  if (discovery.indexOf("plugins/tools") < 0 || discovery.indexOf("plugins/tests") < 0) {
    errors.push("qa.json discovery must include both plugins/tools and plugins/tests");
  }
  var testRunner = qaJson.tools && qaJson.tools["test-runner"];
  var suites = testRunner && testRunner.config && testRunner.config.suites;
  if (Array.isArray(suites) && suites.length) {
    errors.push("ReShade tests must be managed test plugins, not test-runner suites");
  }
  var exclusions = qaJson.scan && qaJson.scan.exclude || [];
  if (exclusions.indexOf("qa/plugins/tools/reshade-shader-harness/**") >= 0) {
    errors.push("the ReShade plugin source must remain visible to QA source scans");
  }

  var packageRoot = path.join(qaRoot, "plugins", "tools", "reshade-shader-harness");
  ["tools/harness/src/cli.ts", "tools/native/reshade-fxc/src/harness_fxc.cpp",
   "config/harness.config.json", "fixtures/shader-groups", "tests/regression/goldens"].forEach(function (relative) {
    if (!fs.existsSync(path.join(packageRoot, relative))) errors.push("missing tool package component: " + relative);
  });
  try {
    var cfg = JSON.parse(fs.readFileSync(path.join(packageRoot, "config", "harness.config.json"), "utf8"));
    ["shadersRoot", "texturesRoot"].forEach(function (key) {
      var resolved = path.resolve(packageRoot, cfg.paths[key]);
      var expected = path.resolve(root, key === "shadersRoot" ? "Shaders" : "Textures");
      if (resolved !== expected) {
        errors.push("config.harness.config.json " + key + " resolves to " +
          resolved + ", expected " + expected);
      }
    });
  } catch (error) {
    errors.push("cannot validate ReShade harness path configuration: " + error.message);
  }

  /* Package-relative roots are a migration contract: packageRoot is four
     parents below the repository root. Catch off-by-one mistakes directly
     rather than waiting for native tooling or GPU tests to fail. */
  if (path.resolve(packageRoot, "../../../../") !== root) {
    errors.push("ReShade package root does not resolve to the repository root at four parent levels");
  }

  var migrationSources = [
    "scripts/echelonfx_validate.py",
    "scripts/runtime-gpu.ts",
    "scripts/echelonfx-architecture-report.ts",
    "scripts/audit-cinematic-family.py",
    "scripts/audit-runtime-warning-classes.py",
    "scripts/audit-uninit-return.py",
    "scripts/generate-echelonfx-dust-mote-atlas.py",
    "tools/native/build.sh",
    "tools/native/build.ps1",
    "tools/native/efx_catalog/build.sh",
    "tools/native/efx_catalog/build.cmd",
    "tools/native/efx_texresize/build.sh",
    "tools/native/efx_texresize/build.cmd"
  ];
  migrationSources.forEach(function (relative) {
    var sourcePath = path.join(packageRoot, relative);
    if (!fs.existsSync(sourcePath)) {
      errors.push("missing migrated source file: " + relative);
      return;
    }
    var source = fs.readFileSync(sourcePath, "utf8");
    if (source.indexOf("qa/integrations/reshade") !== -1) {
      errors.push(relative + " still contains a legacy integration path");
    }
  });

  try {
    var gpuSource = fs.readFileSync(path.join(packageRoot, "scripts", "runtime-gpu.ts"), "utf8");
    if (gpuSource.indexOf("path.resolve(harnessRoot, '../../../..')") === -1) {
      errors.push("runtime-gpu.ts must resolve the repository root four levels above the tool package");
    }
    if (gpuSource.indexOf("path.resolve(harnessRoot, '../../..')") !== -1) {
      errors.push("runtime-gpu.ts contains the obsolete three-level repository root");
    }

    var bashCi = fs.readFileSync(path.join(packageRoot, "ci", "run-local.sh"), "utf8");
    if (bashCi.indexOf('$ROOT/../../../../Shaders') === -1 ||
        bashCi.indexOf('$ROOT/../../../..') === -1 ||
        bashCi.indexOf('$ROOT/../../../../../Shaders') !== -1) {
      errors.push("run-local.sh has an incorrect repository-relative Shaders/codebase root");
    }

    var windowsCi = fs.readFileSync(path.join(packageRoot, "ci", "run-local.ps1"), "utf8");
    if (windowsCi.indexOf('..\\..\\..\\..\\Shaders') === -1) {
      errors.push("run-local.ps1 does not resolve Shaders four levels above the tool package");
    }

    var nativeBuild = fs.readFileSync(path.join(packageRoot, "tools", "native", "build.ps1"), "utf8");
    if (nativeBuild.indexOf('Join-Path $outDir "efx_texresize.exe"') === -1 ||
        nativeBuild.indexOf("efx_texresize (missing staged output") === -1) {
      errors.push("native build.ps1 does not require the freshly staged platform-bin companion");
    }
  } catch (error) {
    errors.push("cannot verify migrated repository-relative paths: " + error.message);
  }

  try {
    var workflow = fs.readFileSync(path.join(root, ".github", "workflows", "shader-harness.yml"), "utf8");
    var mirror = fs.readFileSync(path.join(packageRoot, "ci", "github-actions-shader-harness.yml"), "utf8");
    if (workflow !== mirror) errors.push("shader-harness workflow mirror is out of sync");
    if (workflow.indexOf("bash qa/plugins/tools/reshade-shader-harness/tools/native/build.sh") === -1) {
      errors.push("shader-harness workflow does not invoke the migrated native build orchestrator");
    }
    [
      "reshade-asset-pipeline", "reshade-shader-harness", "reshade-source-audits",
      "reshade-compiler-analysis", "reshade-gpu-validation"
    ].forEach(function (name) {
      if (workflow.indexOf("qa/plugins/tools/" + name + "/plugin.js") === -1) {
        errors.push("shader-harness workflow does not invoke tool plugin " + name);
      }
    });

    var deepWorkflow = fs.readFileSync(
      path.join(root, ".github", "workflows", "echelonfx-deep-validation.yml"), "utf8"
    );
    [
      "reshade-visual-regression", "reshade-source-audits",
      "reshade-compiler-analysis", "reshade-performance-analysis"
    ].forEach(function (name) {
      if (deepWorkflow.indexOf("qa/plugins/tools/" + name + "/plugin.js") === -1) {
        errors.push("deep-validation workflow does not invoke tool plugin " + name);
      }
    });
    if (deepWorkflow.indexOf("qa/plugins/tests/reshade-harness-selftest/plugin.js") === -1) {
      errors.push("deep-validation workflow does not invoke the managed ReShade harness test plugin");
    }
  } catch (error) {
    errors.push("cannot verify ReShade workflow/plugin wiring: " + error.message);
  }

  return { checks: TOOL_PLUGINS.length + TEST_PLUGINS.length + migrationSources.length + 17, errors: errors };
}

module.exports = { selfTest: selfTest, verify: verify };
