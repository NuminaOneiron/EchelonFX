"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/contract.js — plugin contract enforcement.

   Every tool and test in this harness is a plugin. A plugin directory is any
   directory under a discovery root that contains plugin.js; the module must
   satisfy this contract or the run aborts with exit code 2 — a plugin with a
   broken shape never runs "sort of": it either satisfies the contract or the
   harness refuses to start. This is the universal extension point: new tools
   and tests are added by dropping new plugin directories, nothing else.

   Manifest (module.exports of plugin.js):
     name         required   kebab-case, must equal the directory name
     kind         required   "tool" | "test"
     version      required   semver x.y.z
     description  required   one line
     requires     optional   plugin names that must run before this one
                 (a data/service dependency — ordering plus skip chaining;
                 reusing a sibling lib's PURE code via require needs no
                 declaration: libs load standalone and never carry state)
     provides     optional   capability tags (documentation)
     cli          optional   standalone-CLI metadata: {usage?, options?} —
                 every plugin is a CLI (run its plugin.js with --help);
                 options override config keys via flag targets
   Lifecycle hooks (all receive the wired ctx):
     init(ctx)     required   idempotent autonomous setup; may return {service}
     run(ctx)      required   returns {status, summary, metrics?, artifacts?}
     verify(ctx)   optional   post-run integrity check, same result shape
     finalize(ctx) optional   pre-commit finalization; aggregate is provisional
     commit(ctx)   optional   post-finalization commit; called only when green
     cleanup(ctx)  optional   transient cleanup, called in reverse order

   Result shape (required for run; optional hooks validate it when returned):
     status    "pass" | "fail" | "skip"
     summary   string, <= 400 UTF-16 code units
     metrics   optional object of numbers
     artifacts optional array of path strings
     findings  optional array of finding objects (plain objects; the run
               report carries them through, capped at 500 entries)

   Finding shape (gate plugins report these inside their summaries/report):
     {type, checkId, severity: error|warn|info, file, line?, symbol?, evidence, verdict}

   Exit policy: contract violations contribute exit code 2.
   ───────────────────────────────────────────────────────────────────────────── */

var NAME_RE = /^[a-z][a-z0-9-]*$/;
var VERSION_RE = /^\d+\.\d+\.\d+$/;
var KINDS = ["tool", "test"];
var STATUSES = ["pass", "fail", "skip"];
var OPTIONAL_HOOKS = ["verify", "finalize", "commit", "cleanup"];
var CLI_OPTION_TYPES = ["flag", "value", "array"];
var CLI_OPTION_PARSES = ["string", "int", "number"];
var CLI_RESERVED = ["help", "version", "json", "quiet", "label", "fix"];

/* Standalone-CLI metadata: {usage?: string, options?: [...]}. Every option
   is {name, type, description, target?, parse?} — name is a flag word,
   type says how it parses, target is the dot path into the plugin config
   the flag overrides (defaults to the name), parse coerces value/array
   types. Reserved flag names and duplicate names refuse loudly — a CLI
   surface that silently shadows a standard flag is a contract violation. */
function validateCli(cli, pluginName) {
  var errors = [];
  if (!isPlain(cli)) {
    return ["cli must be an object {usage?, options?}"];
  }
  if (cli.usage !== undefined && (typeof cli.usage !== "string" || !cli.usage.trim())) {
    errors.push("cli.usage must be a non-empty string");
  }
  if (cli.options !== undefined) {
    if (!Array.isArray(cli.options)) {
      errors.push("cli.options must be an array");
    } else {
      var seen = {};
      for (var i = 0; i < cli.options.length; i++) {
        var o = cli.options[i];
        var where = "cli.options[" + i + "] of " + pluginName;
        if (!o || typeof o !== "object" || Array.isArray(o)) {
          errors.push(where + " must be an object");
          continue;
        }
        if (typeof o.name !== "string" || !NAME_RE.test(o.name)) {
          errors.push(where + ".name must be kebab-case, got: " + JSON.stringify(o.name));
        } else if (CLI_RESERVED.indexOf(o.name) !== -1) {
          errors.push(where + ".name is reserved (standard flag): " + o.name);
        } else if (seen[o.name]) {
          errors.push(where + ".name is duplicate: " + o.name);
        }
        seen[o.name] = true;
        if (CLI_OPTION_TYPES.indexOf(o.type) === -1) {
          errors.push(where + ".type must be " + CLI_OPTION_TYPES.join("|") +
            ", got: " + JSON.stringify(o.type));
        }
        if (typeof o.description !== "string" || !o.description.trim()) {
          errors.push(where + ".description must be a non-empty string");
        }
        if (o.target !== undefined && (typeof o.target !== "string" || !o.target)) {
          errors.push(where + ".target must be a non-empty dot path");
        }
        if (o.parse !== undefined && CLI_OPTION_PARSES.indexOf(o.parse) === -1) {
          errors.push(where + ".parse must be " + CLI_OPTION_PARSES.join("|") +
            ", got: " + JSON.stringify(o.parse));
        }
        if (o.value !== undefined) {
          if (o.type !== "flag" || typeof o.value !== "boolean") {
            errors.push(where + ".value is only valid on flag options and must be a boolean" +
              " (the value the flag assigns — negation flags carry false)");
          }
        }
      }
    }
  }
  return errors;
}

function isPlain(v) {
  return !!v && typeof v === "object" && !Array.isArray(v);
}

function isFn(v) {
  return typeof v === "function";
}

/* Validate a plugin module against the contract. dirName is the plugin's
   directory name (the manifest name must equal it — structural consistency:
   what the filesystem says and what the code says can never disagree). */
function validatePlugin(mod, dirName) {
  var errors = [];
  if (!mod || typeof mod !== "object" || Array.isArray(mod)) {
    return { ok: false, errors: ["plugin.js must export an object"] };
  }
  if (typeof mod.name !== "string" || !NAME_RE.test(mod.name)) {
    errors.push("name must be kebab-case ([a-z][a-z0-9-]*), got: " + JSON.stringify(mod.name));
  } else if (dirName !== undefined && mod.name !== dirName) {
    errors.push('name "' + mod.name + '" must equal its directory name "' + dirName + '"');
  }
  if (KINDS.indexOf(mod.kind) === -1) {
    errors.push('kind must be "tool" or "test", got: ' + JSON.stringify(mod.kind));
  }
  if (typeof mod.version !== "string" || !VERSION_RE.test(mod.version)) {
    errors.push("version must be x.y.z, got: " + JSON.stringify(mod.version));
  }
  if (typeof mod.description !== "string" || !mod.description.trim()) {
    errors.push("description must be a non-empty string");
  }
  if (mod.requires !== undefined) {
    if (!Array.isArray(mod.requires)) {
      errors.push("requires must be an array of plugin names");
    } else {
      var seen = {};
      for (var i = 0; i < mod.requires.length; i++) {
        var r = mod.requires[i];
        if (typeof r !== "string" || !NAME_RE.test(r)) {
          errors.push("requires entry invalid: " + JSON.stringify(r));
        } else if (r === mod.name) {
          errors.push("a plugin cannot require itself: " + r);
        } else if (seen[r]) {
          errors.push("requires has duplicate entry: " + r);
        }
        seen[r] = true;
      }
    }
  }
  if (mod.provides !== undefined) {
    if (!Array.isArray(mod.provides)) errors.push("provides must be an array of strings");
    else {
      for (var j = 0; j < mod.provides.length; j++) {
        if (typeof mod.provides[j] !== "string") errors.push("provides entries must be strings");
      }
    }
  }
  if (mod.cli !== undefined) {
    errors = errors.concat(validateCli(mod.cli, typeof mod.name === "string" ? mod.name : "<unnamed>"));
  }
  if (!isFn(mod.init)) errors.push("init(ctx) function is required");
  if (!isFn(mod.run)) errors.push("run(ctx) function is required");
  for (var k = 0; k < OPTIONAL_HOOKS.length; k++) {
    var hook = OPTIONAL_HOOKS[k];
    if (mod[hook] !== undefined && !isFn(mod[hook])) errors.push(hook + " must be a function when present");
  }
  return { ok: errors.length === 0, errors: errors };
}

/* Validate a run/verify result. A plugin returning a malformed result is a
   contract violation, not a silent pass. */
function validateResult(result) {
  var errors = [];
  if (!result || typeof result !== "object" || Array.isArray(result)) {
    return { ok: false, errors: ["result must be an object {status, summary, ...}"] };
  }
  if (STATUSES.indexOf(result.status) === -1) {
    errors.push('status must be pass|fail|skip, got: ' + JSON.stringify(result.status));
  }
  if (typeof result.summary !== "string") errors.push("summary must be a string");
  else if (result.summary.length > 400) errors.push("summary must be <= 400 chars, got " + result.summary.length);
  if (result.metrics !== undefined) {
    if (!result.metrics || typeof result.metrics !== "object" || Array.isArray(result.metrics)) {
      errors.push("metrics must be an object of numbers");
    } else {
      var keys = Object.keys(result.metrics);
      for (var i = 0; i < keys.length; i++) {
        if (typeof result.metrics[keys[i]] !== "number" || !isFinite(result.metrics[keys[i]])) {
          errors.push("metrics." + keys[i] + " must be a finite number");
        }
      }
    }
  }
  if (result.artifacts !== undefined) {
    if (!Array.isArray(result.artifacts)) errors.push("artifacts must be an array of path strings");
    else {
      for (var j = 0; j < result.artifacts.length; j++) {
        if (typeof result.artifacts[j] !== "string") errors.push("artifacts entries must be strings");
      }
    }
  }
  if (result.findings !== undefined) {
    if (!Array.isArray(result.findings)) {
      errors.push("findings must be an array of finding objects");
    } else {
      for (var fi = 0; fi < result.findings.length; fi++) {
        var f = result.findings[fi];
        if (!f || typeof f !== "object" || Array.isArray(f)) {
          errors.push("findings[" + fi + "] must be a plain object");
          continue;
        }
        /* The shared finding shape (result.schema.json): type, severity,
           checkId, evidence — the four keys every tool's findings carry, so
           a diff or a cross-runtime comparison can rely on them. Extra
           keys (file, line, symbol, verdict, ...) stay optional. */
        if (typeof f.type !== "string") {
          errors.push("findings[" + fi + "].type must be a string");
        }
        if (f.severity !== "error" && f.severity !== "warn" && f.severity !== "info") {
          errors.push("findings[" + fi + "].severity must be one of \"error\"|\"warn\"|\"info\"");
        }
        if (typeof f.checkId !== "string") {
          errors.push("findings[" + fi + "].checkId must be a string");
        }
        if (typeof f.evidence !== "string") {
          errors.push("findings[" + fi + "].evidence must be a string");
        }
      }
    }
  }
  return { ok: errors.length === 0, errors: errors };
}

/* Validate the shared lifecycle specification before self-tests consume it.
   The arrays are minimum requirements, so future compatible hooks may be
   added without making an older runtime reject the document. */
function validateHarnessContract(document) {
  var errors = [];
  if (!isPlain(document) || document.specVersion !== 1) {
    return { ok: false, errors: ["harness contract must declare specVersion 1"] };
  }
  var result = document.result;
  var summary = result && result.summary;
  if (!isPlain(summary) || summary.type !== "string" || summary.maxUtf16CodeUnits !== 400) {
    errors.push("result.summary must declare a 400 UTF-16 code-unit limit");
  }
  var lifecycle = document.pluginLifecycle;
  if (!isPlain(lifecycle)) {
    errors.push("pluginLifecycle must be an object");
  } else {
    ["init", "run"].forEach(function (name) {
      if (!Array.isArray(lifecycle.requiredHooks) || lifecycle.requiredHooks.indexOf(name) < 0) {
        errors.push("pluginLifecycle.requiredHooks must include " + name);
      }
    });
    ["verify", "finalize", "commit", "cleanup"].forEach(function (name) {
      if (!Array.isArray(lifecycle.optionalHooks) || lifecycle.optionalHooks.indexOf(name) < 0) {
        errors.push("pluginLifecycle.optionalHooks must include " + name);
      }
    });
    if (!Array.isArray(lifecycle.resultRequiredFor) || lifecycle.resultRequiredFor.indexOf("run") < 0) {
      errors.push("pluginLifecycle.resultRequiredFor must include run");
    }
    ["verify", "finalize", "commit"].forEach(function (name) {
      if (!Array.isArray(lifecycle.resultOptionalFor) || lifecycle.resultOptionalFor.indexOf(name) < 0) {
        errors.push("pluginLifecycle.resultOptionalFor must include " + name);
      }
    });
    ["init", "cleanup"].forEach(function (name) {
      if (!Array.isArray(lifecycle.noResultFor) || lifecycle.noResultFor.indexOf(name) < 0) {
        errors.push("pluginLifecycle.noResultFor must include " + name);
      }
    });
    if (lifecycle.cleanupOrder !== "reverse execution order") {
      errors.push('pluginLifecycle.cleanupOrder must be "reverse execution order"');
    }
    if (!Array.isArray(lifecycle.commitCondition) || lifecycle.commitCondition.length === 0) {
      errors.push("pluginLifecycle.commitCondition must be a non-empty array");
    }
  }
  return { ok: errors.length === 0, errors: errors };
}

/* Validate the shared cross-runtime result corpus. Keeping this helper beside
   validateResult ensures the conformance suite exercises the production
   validator rather than a test-only reimplementation. */
function validateResultFixtures(document) {
  var errors = [];
  if (!isPlain(document) || document.specVersion !== 1 || !Array.isArray(document.cases)) {
    return { ok: false, errors: ["fixture document must contain specVersion 1 and a cases array"] };
  }
  var seen = Object.create(null);
  document.cases.forEach(function (fixture, index) {
    var label = "case[" + index + "]";
    if (!isPlain(fixture) || typeof fixture.name !== "string" || !fixture.name ||
        typeof fixture.valid !== "boolean" || !Object.prototype.hasOwnProperty.call(fixture, "value")) {
      errors.push(label + " must contain name, boolean valid, and value");
      return;
    }
    if (seen[fixture.name]) errors.push(label + " duplicates fixture name " + fixture.name);
    seen[fixture.name] = true;
    var candidate = fixture.value;
    if (fixture.valueFactory !== undefined) {
      var factory = fixture.valueFactory;
      if (!isPlain(factory) || factory.kind !== "repeat-string" ||
          factory.field !== "summary" || typeof factory.character !== "string" ||
          factory.character.length < 1 || factory.character.length > 8 || typeof factory.count !== "number" ||
          !isFinite(factory.count) || factory.count < 0 || Math.floor(factory.count) !== factory.count ||
          factory.count > 10000 || !isPlain(fixture.value)) {
        errors.push(fixture.name + ": unsupported or malformed valueFactory");
        return;
      }
      candidate = Object.assign({}, fixture.value);
      candidate.summary = factory.character.repeat(factory.count);
    }
    var actual = validateResult(candidate);
    if (actual.ok !== fixture.valid) {
      errors.push(fixture.name + ": expected " + (fixture.valid ? "valid" : "invalid") +
        " but validator returned " + (actual.ok ? "valid" : "invalid") +
        (actual.errors.length ? " (" + actual.errors.join("; ") + ")" : ""));
    }
  });
  if (!document.cases.length) errors.push("fixture corpus must not be empty");
  return { ok: errors.length === 0, errors: errors };
}

module.exports = {
  validatePlugin: validatePlugin,
  validateResult: validateResult,
  validateHarnessContract: validateHarnessContract,
  validateResultFixtures: validateResultFixtures
};
